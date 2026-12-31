import Foundation
import XCTest
@testable import RevDeskCore

final class DevicePairingTests: XCTestCase {
    private let deviceId = Data((0..<16).map { UInt8($0) })
    private let hostId = Data((0..<16).map { UInt8(0xA0 + $0) })

    func testHelloIdentityRoundTripAfterBaseHello() throws {
        let hello = HelloPayload(udpPort: 1, width: 1280, height: 800, fps: 60, bitrateKbps: 2500, transport: .udp,
                                 capabilities: [.touchInput, .pairing])
        var payload = hello.encode()
        payload.append(HelloIdentity(deviceId: deviceId, name: "SM-T285").encode())
        // Base HELLO still decodes (older-host view) and the identity follows it.
        XCTAssertEqual(try HelloPayload.decode(payload), hello)
        let identity = try XCTUnwrap(HelloIdentity.decode(helloPayload: payload))
        XCTAssertEqual(identity.deviceId, deviceId)
        XCTAssertEqual(identity.name, "SM-T285")
        XCTAssertNil(HelloIdentity.decode(helloPayload: hello.encode()))
    }

    func testDeviceKeyMatchesBothSidesAndProofVerifies() {
        let nonce = Data(repeating: 7, count: 32)
        let a = DevicePairing.deriveDeviceKey(secret: "123456", nonce: nonce, deviceId: deviceId, hostId: hostId)
        let b = DevicePairing.deriveDeviceKey(secret: "123456", nonce: nonce, deviceId: deviceId, hostId: hostId)
        let other = DevicePairing.deriveDeviceKey(secret: "654321", nonce: nonce, deviceId: deviceId, hostId: hostId)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, other)
        XCTAssertEqual(a.count, 32)
        let challenge = Data(repeating: 9, count: 32)
        let proof = DevicePairing.computeProof(deviceKey: a, nonce: challenge)
        XCTAssertTrue(DevicePairing.verifyProof(deviceKey: a, nonce: challenge, proof: proof))
        XCTAssertFalse(DevicePairing.verifyProof(deviceKey: other, nonce: challenge, proof: proof))
        // A device proof is not a valid PIN proof and vice versa.
        XCTAssertFalse(PairingCrypto.verifyProof(pin: "123456", nonce: challenge, proof: proof))
    }

    /// Fixed vector shared with the Android DevicePairingTest so both sides derive the same key.
    func testKnownVector() {
        let key = DevicePairing.deriveDeviceKey(
            secret: "123456", nonce: Data(repeating: 1, count: 32), deviceId: deviceId, hostId: hostId)
        XCTAssertEqual(DevicePairing.hex(key), Self.vectorHex)
    }

    /// Independent reference (Python hmac), also asserted by the Android tests.
    static let vectorHex = "0d16cd1ce71cedd9252f6435c0e01f828b8bebcc43d8285135d166639dd0d916"

    func testChallengeAndAuthOkExtensionsLayout() {
        let nonce = Data(repeating: 3, count: 32)
        let challenge = PairingChallenge(nonce: nonce, knownDevice: true, hostId: hostId).encode()
        XCTAssertEqual(challenge.count, 49)
        XCTAssertEqual(challenge[32], 1)
        XCTAssertEqual(challenge.suffix(16), hostId)
        let ok = AuthOkPairing(status: .newlyPaired, hostId: hostId, hostName: "RevDesk @ Mac").encode()
        XCTAssertEqual(ok[0], 1)
        XCTAssertEqual(ok.subdata(in: 1..<17), hostId)
        XCTAssertEqual(Int(ok[17]), "RevDesk @ Mac".utf8.count)
    }

    func testUtf8PrefixKeepsCharactersWhole() {
        XCTAssertEqual(DevicePairing.utf8Prefix("ééé", maxBytes: 5).count, 4)
        XCTAssertEqual(DevicePairing.sanitizeName("  \u{7}Tab\n ", fallback: "x"), "Tab")
        XCTAssertEqual(DevicePairing.sanitizeName("   ", fallback: "Tablet"), "Tablet")
    }

    func testStorePersistsHostIdAndDevices() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("paired.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PairedDeviceStore(url: url)
        let hostIdFirst = store.hostId
        XCTAssertTrue(store.autoApprove)
        store.remember(deviceId: deviceId, name: "SM-T285", key: Data(repeating: 5, count: 32))
        store.markSeen(deviceId: deviceId, connection: "USB · TCP")
        store.rename(id: DevicePairing.hex(deviceId), to: "Tab dapur")

        let reloaded = PairedDeviceStore(url: url)
        XCTAssertEqual(reloaded.hostId, hostIdFirst)
        XCTAssertEqual(reloaded.devices.count, 1)
        XCTAssertEqual(reloaded.devices[0].name, "Tab dapur")
        XCTAssertEqual(reloaded.devices[0].lastConnection, "USB · TCP")
        XCTAssertEqual(reloaded.key(for: deviceId), Data(repeating: 5, count: 32))
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        reloaded.remove(id: DevicePairing.hex(deviceId))
        XCTAssertNil(PairedDeviceStore(url: url).key(for: deviceId))
    }

    func testStoreCapsDeviceCount() {
        let store = PairedDeviceStore(url: nil)
        for i in 0..<(PairedDeviceStore.maxDevices + 2) {
            store.remember(deviceId: Data(repeating: UInt8(i), count: 16), name: "T\(i)", key: Data(count: 32),
                           now: Date(timeIntervalSince1970: TimeInterval(i)))
        }
        XCTAssertEqual(store.devices.count, PairedDeviceStore.maxDevices)
        XCTAssertNil(store.key(for: Data(repeating: 0, count: 16)))
    }

    func testKnownConnectionsTracksMultipleRoutesAndPreservesOnRekey() {
        let store = PairedDeviceStore(url: nil)
        store.remember(deviceId: deviceId, name: "SM-T285", key: Data(repeating: 1, count: 32))
        store.markSeen(deviceId: deviceId, connection: "WSS · TCP")
        store.markSeen(deviceId: deviceId, connection: "LAN · UDP")
        store.markSeen(deviceId: deviceId, connection: "USB · TCP")
        store.markSeen(deviceId: deviceId, connection: "LAN · TCP")
        XCTAssertEqual(store.devices[0].knownConnections, ["USB", "LAN", "WSS"])
        store.remember(deviceId: deviceId, name: "SM-T285", key: Data(repeating: 2, count: 32))
        XCTAssertEqual(store.devices[0].knownConnections, ["USB", "LAN", "WSS"])
        XCTAssertEqual(store.devices[0].lastConnection, "LAN · TCP")
    }

    func testHostRoutesPayloadRoundTripAndValidation() throws {
        let routes = [
            HostRoute(kind: .usb, host: "127.0.0.1", port: 47_910),
            HostRoute(kind: .lan, host: "192.168.1.42", port: 47_910),
            HostRoute(kind: .remote, host: "100.70.1.2", port: 47_910),
            HostRoute(kind: .wss, host: "wss://relay.example.workers.dev/", port: 443),
        ]
        let encoded = HostRoutesPayload(routes: routes).encode()
        let decoded = try HostRoutesPayload.decode(encoded)
        XCTAssertEqual(decoded.routes, routes)

        // Encoder drops insecure ws:// and non-loopback USB entries.
        let filtered = HostRoutesPayload(routes: [
            HostRoute(kind: .wss, host: "ws://insecure.example.com/", port: 80),
            HostRoute(kind: .usb, host: "192.168.1.42", port: 47_910),
            HostRoute(kind: .lan, host: "192.168.1.42", port: 47_910),
        ]).encode()
        XCTAssertEqual(try HostRoutesPayload.decode(filtered).routes.count, 1)
    }
}
