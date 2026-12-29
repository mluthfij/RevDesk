import XCTest
@testable import RevDeskCore

final class TunnelRelayTests: XCTestCase {
    private let token = String(repeating: "a1", count: 32)

    func testDecodeAcceptsWssAndLongTokenOnly() {
        let good = TunnelRelayConfig.decode(Data(#"{"url":"wss://revdesk-relay-1a2b.me.workers.dev","token":"\#(token)","worker":"x"}"#.utf8))
        XCTAssertEqual(good?.url, "wss://revdesk-relay-1a2b.me.workers.dev/")
        XCTAssertEqual(good?.token, token)
        XCTAssertNil(TunnelRelayConfig.decode(Data(#"{"url":"ws://example.com","token":"\#(token)"}"#.utf8)))
        XCTAssertNil(TunnelRelayConfig.decode(Data(#"{"url":"ws://127.0.0.1:9","token":"\#(token)"}"#.utf8)))
        XCTAssertNil(TunnelRelayConfig.decode(Data(#"{"url":"wss://r.workers.dev","token":"short"}"#.utf8)))
        XCTAssertNil(TunnelRelayConfig.decode(Data("not json".utf8)))
    }

    func testQuickTunnelHost() {
        XCTAssertEqual(TunnelRelayConfig.quickTunnelHost("wss://Brave-Cat-12.trycloudflare.com"), "brave-cat-12.trycloudflare.com")
        XCTAssertNil(TunnelRelayConfig.quickTunnelHost("wss://api.trycloudflare.com"))
        XCTAssertNil(TunnelRelayConfig.quickTunnelHost("wss://revdesk.example.com"))
        XCTAssertNil(TunnelRelayConfig.quickTunnelHost("wss://evil.trycloudflare.com.example.com"))
        XCTAssertNil(TunnelRelayConfig.quickTunnelHost("Named Tunnel active"))
    }

    func testRegisterRequest() throws {
        let relay = TunnelRelayConfig(url: "wss://revdesk-relay-1a2b.me.workers.dev/", token: token)
        let request = try XCTUnwrap(relay.registerRequest(quickTunnelUrl: "wss://brave-cat-12.trycloudflare.com"))
        XCTAssertEqual(request.url?.absoluteString, "https://revdesk-relay-1a2b.me.workers.dev/_revdesk/register")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        let body = try JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: String]
        XCTAssertEqual(body, ["host": "brave-cat-12.trycloudflare.com"])
        XCTAssertNil(relay.registerRequest(quickTunnelUrl: "wss://revdesk.example.com"))
    }
}
