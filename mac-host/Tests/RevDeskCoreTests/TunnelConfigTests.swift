import XCTest
@testable import RevDeskCore

final class TunnelConfigTests: XCTestCase {
    func testParseTunnelUrlAcceptsWssAndLoopbackWsOnly() {
        let wss = TunnelConfig.parseTunnelUrl("  WSS://revdesk.example.com  ")
        XCTAssertEqual(wss?.host, "revdesk.example.com")
        XCTAssertEqual(wss?.port, 443)
        XCTAssertEqual(wss?.path, "/")
        XCTAssertEqual(wss?.secure, true)
        XCTAssertEqual(wss?.urlString, "wss://revdesk.example.com/")

        let custom = TunnelConfig.parseTunnelUrl("wss://sub.domain.test:8443/ws/revdesk?v=1")
        XCTAssertEqual(custom?.host, "sub.domain.test")
        XCTAssertEqual(custom?.port, 8443)
        XCTAssertEqual(custom?.path, "/ws/revdesk?v=1")
        XCTAssertEqual(custom?.secure, true)

        let v4Loop = TunnelConfig.parseTunnelUrl("ws://127.0.0.1:47911")
        XCTAssertEqual(v4Loop?.host, "127.0.0.1")
        XCTAssertEqual(v4Loop?.port, 47911)
        XCTAssertEqual(v4Loop?.secure, false)

        let v6Loop = TunnelConfig.parseTunnelUrl("ws://[::1]:47911/stream")
        XCTAssertEqual(v6Loop?.host, "::1")
        XCTAssertEqual(v6Loop?.port, 47911)
        XCTAssertEqual(v6Loop?.path, "/stream")

        XCTAssertNotNil(TunnelConfig.parseTunnelUrl("ws://localhost:47911"))

        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://1.2.3.4:47911"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("ws://192.168.1.7:47911"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("http://revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("https://revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://user:pass@revdesk.example.com"))
        XCTAssertNil(TunnelConfig.parseTunnelUrl("wss://revdesk.example.com:99999"))
    }

    func testParseQuickTunnelUrlHandlesBoxBordersAnsiAndTrailingPunctuation() {
        let box = """
            2026-12-24T08:30:00Z INF +------------------------------------------------------------------+
            2026-12-24T08:30:00Z INF |  https://quiet-river-42.trycloudflare.com                        |
            2026-12-24T08:30:00Z INF +------------------------------------------------------------------+
            """
        XCTAssertEqual(TunnelConfig.parseQuickTunnelUrl(from: box), "wss://quiet-river-42.trycloudflare.com")

        let ansiAndPunct = "Ready at \u{001B}[32mhttps://blue-sky.trycloudflare.com.\u{001B}[0m"
        XCTAssertEqual(TunnelConfig.parseQuickTunnelUrl(from: ansiAndPunct), "wss://blue-sky.trycloudflare.com")

        let apiDomain = "https://api.trycloudflare.com/tunnel"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: apiDomain))

        let unrelated = "https://example.com/trycloudflare.com"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: unrelated))

        let evilSuffix = "https://foo.trycloudflare.com.evil.com/path"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: evilSuffix))
        let evilHyphen = "https://foo.trycloudflare.com-evil.net"
        XCTAssertNil(TunnelConfig.parseQuickTunnelUrl(from: evilHyphen))
    }

    func testTunnelSecretRejectsSixDigitPinAndAcceptsStrongPassphrase() {
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("123456"))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("short-pass"))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret(String(repeating: "a", count: 129)))
        XCTAssertFalse(TunnelConfig.isValidTunnelSecret("strong-pass\nline2"))
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret("revdesk-cafe-2026"))
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret(String(repeating: "z", count: 12)))
    }

    func testGenerateTunnelPassphraseAndDefaultPort() {
        let first = TunnelConfig.generateTunnelPassphrase()
        let second = TunnelConfig.generateTunnelPassphrase()
        XCTAssertEqual(first.count, 16)
        XCTAssertTrue(TunnelConfig.isValidTunnelSecret(first))
        XCTAssertFalse(PairingCrypto.isValidPin(first))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(TunnelConfig.defaultTunnelPort(for: 47_910), 47_911)
        XCTAssertEqual(TunnelConfig.defaultTunnelPort(for: 65_535), 65_534)
    }
}
