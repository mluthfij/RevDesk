import XCTest
@testable import RevDeskCore

final class QrPayloadTests: XCTestCase {
    func testEncodeAndDecodeLanVpnAndWssPayloads() {
        let lan = QrPayload(mode: .lan, host: "192.168.88.117", port: 47_910, secret: "123456")
        let lanUri = lan.encodeURI()
        XCTAssertNotNil(lanUri)
        XCTAssertEqual(lanUri, "revdesk://connect?mode=lan&host=192.168.88.117&port=47910&secret=123456")
        XCTAssertEqual(QrPayload.decodeURI(lanUri!), lan)

        let vpn = QrPayload(mode: .remote, host: "[fd00::1]", port: 47_910, secret: "pass+with&chars=2026!")
        let vpnUri = vpn.encodeURI()
        XCTAssertNotNil(vpnUri)
        let decodedVpn = QrPayload.decodeURI(vpnUri!)
        XCTAssertEqual(decodedVpn?.mode, .remote)
        XCTAssertEqual(decodedVpn?.host, "fd00::1")
        XCTAssertEqual(decodedVpn?.port, 47_910)
        XCTAssertEqual(decodedVpn?.secret, "pass+with&chars=2026!")

        let wss = QrPayload(mode: .wss, host: "wss://quiet-river-42.trycloudflare.com", port: 443, secret: "CB4eMirwhKU2Kpmx")
        let wssUri = wss.encodeURI()
        XCTAssertNotNil(wssUri)
        let decodedWss = QrPayload.decodeURI(wssUri!)
        XCTAssertEqual(decodedWss?.mode, .wss)
        XCTAssertEqual(decodedWss?.host, "wss://quiet-river-42.trycloudflare.com/")
        XCTAssertEqual(decodedWss?.port, 443)
        XCTAssertEqual(decodedWss?.secret, "CB4eMirwhKU2Kpmx")
    }

    func testRejectsWeakWssSecretAndNonLoopbackWsAndInvalidUris() {
        XCTAssertNil(QrPayload(mode: .wss, host: "wss://foo.trycloudflare.com", port: 443, secret: "123456").encodeURI())
        XCTAssertNil(QrPayload(mode: .wss, host: "ws://example.com", port: 80, secret: "CB4eMirwhKU2Kpmx").encodeURI())
        XCTAssertNil(QrPayload(mode: .lan, host: "", port: 47_910, secret: "123456").encodeURI())
        XCTAssertNil(QrPayload(mode: .lan, host: "192.168.1.7", port: 0, secret: "123456").encodeURI())
        XCTAssertNil(QrPayload.decodeURI("https://example.com?mode=lan&host=1.2.3.4&port=47910&secret=123456"))
        XCTAssertNil(QrPayload.decodeURI("revdesk://connect?mode=wss&host=wss://foo.trycloudflare.com&port=443&secret=123456"))
        XCTAssertNil(QrPayload.decodeURI("revdesk://connect?mode=lan&host=192.168.1.7&port=47910"))
    }
}

final class QrPayloadMultiRouteTests: XCTestCase {
    func testAllInOnePayloadRoundTripsEveryRouteInOrder() throws {
        let secret = "kunci-panjang-123"
        let routes = [
            QrPayload.Route(mode: .usb, host: "127.0.0.1", port: 47910),
            QrPayload.Route(mode: .lan, host: "192.168.1.42", port: 47910),
            QrPayload.Route(mode: .remote, host: "10.213.157.167", port: 47910),
            QrPayload.Route(mode: .wss, host: "wss://abc-def.trycloudflare.com", port: 443),
        ]
        let payload = try XCTUnwrap(QrPayload(routes: routes, secret: secret))
        let uri = try XCTUnwrap(payload.encodeURI())
        // Legacy fields repeat the first route for tablets that predate `r`.
        XCTAssertTrue(uri.contains("mode=usb&host=127.0.0.1&port=47910"))
        let decoded = try XCTUnwrap(QrPayload.decodeURI(uri))
        XCTAssertEqual(decoded.routes.map { $0.mode }, [.usb, .lan, .remote, .wss])
        XCTAssertTrue(decoded.routes[3].host.hasPrefix("wss://abc-def.trycloudflare.com"))
        XCTAssertEqual(decoded.routes[3].port, 443)
        XCTAssertEqual(decoded.secret, secret)
    }

    func testRoutesInvalidForTheSecretAreDropped() throws {
        // A 6-digit PIN cannot be used over WSS: that route is left out, the rest stays.
        let payload = try XCTUnwrap(QrPayload(routes: [
            QrPayload.Route(mode: .wss, host: "wss://abc.trycloudflare.com", port: 443),
            QrPayload.Route(mode: .lan, host: "192.168.1.42", port: 47910),
            QrPayload.Route(mode: .lan, host: "192.168.1.42", port: 47910),
        ], secret: "123456"))
        XCTAssertEqual(payload.routes.count, 1)
        XCTAssertEqual(payload.mode, .lan)
        XCTAssertNil(QrPayload(routes: [], secret: "123456"))
        // A single route keeps the exact legacy URI (no `r=`).
        XCTAssertFalse(try XCTUnwrap(payload.encodeURI()).contains("r="))
    }
}
