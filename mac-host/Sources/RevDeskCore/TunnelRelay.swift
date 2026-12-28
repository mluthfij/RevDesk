import Foundation

/// A fixed `wss://` address (the RevDesk relay Worker on workers.dev, see `cloudflare-relay/`) in front
/// of the Quick Tunnel, whose trycloudflare.com hostname changes every time the host starts. The host
/// registers each new hostname with the relay and shows the relay's address instead, so the tablet's
/// saved URL keeps working.
///
/// Read from `~/Library/Application Support/RevDesk/tunnel-relay.json` (written by
/// `cloudflare-relay/deploy.sh`, mode 0600), shared by RevDesk.app and the CLI.
public struct TunnelRelayConfig: Equatable, Sendable, Codable {
    /// The relay's `wss://` address the tablet connects to.
    public let url: String
    /// Bearer token the relay requires to accept a new tunnel hostname. Never logged.
    public let token: String

    public init(url: String, token: String) {
        self.url = url
        self.token = token
    }

    public static func defaultURL() -> URL {
        PairedDeviceStore.defaultURL().deletingLastPathComponent().appendingPathComponent("tunnel-relay.json")
    }

    /// nil when there is no file, or it does not hold a `wss://` address and a long enough token.
    public static func load(from file: URL = defaultURL()) -> TunnelRelayConfig? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return decode(data)
    }

    public static func decode(_ data: Data) -> TunnelRelayConfig? {
        guard let config = try? JSONDecoder().decode(TunnelRelayConfig.self, from: data),
              let endpoint = TunnelConfig.parseTunnelUrl(config.url), endpoint.secure,
              config.token.count >= 32
        else { return nil }
        return TunnelRelayConfig(url: endpoint.urlString, token: config.token)
    }

    /// The hostname of a Quick Tunnel `wss://<name>.trycloudflare.com` URL; nil for anything else.
    public static func quickTunnelHost(_ url: String) -> String? {
        guard let endpoint = TunnelConfig.parseTunnelUrl(url), endpoint.secure else { return nil }
        let host = endpoint.host.lowercased()
        guard host.hasSuffix(".trycloudflare.com"), host != "api.trycloudflare.com",
              TunnelConfig.parseQuickTunnelUrl(from: "https://\(host)") == "wss://\(host)"
        else { return nil }
        return host
    }

    /// `POST https://<relay>/_revdesk/register` with `{"host": "<name>.trycloudflare.com"}`.
    public func registerRequest(quickTunnelUrl: String) -> URLRequest? {
        guard let host = Self.quickTunnelHost(quickTunnelUrl),
              let endpoint = TunnelConfig.parseTunnelUrl(url)
        else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = endpoint.host
        if endpoint.port != 443 { components.port = Int(endpoint.port) }
        components.path = "/_revdesk/register"
        guard let target = components.url,
              let body = try? JSONSerialization.data(withJSONObject: ["host": host])
        else { return nil }
        var request = URLRequest(url: target, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }
}
