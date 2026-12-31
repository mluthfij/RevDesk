import XCTest
@testable import RevDeskCore

final class RemoteSupportTests: XCTestCase {
    func testSecretValidationAcceptsPinOrLongPassphrase() {
        XCTAssertTrue(PairingCrypto.isValidPin("123456"))
        XCTAssertTrue(PairingCrypto.isValidSecret("123456"))
        XCTAssertTrue(PairingCrypto.isValidSecret("revdesk-rumah-aman-2026"))
        XCTAssertTrue(PairingCrypto.isValidSecret(String(repeating: "a", count: 12)))
        XCTAssertTrue(PairingCrypto.isValidSecret(String(repeating: "k", count: 128)))
        XCTAssertTrue(PairingCrypto.isValidSecret("secret with spaces 99"))

        XCTAssertFalse(PairingCrypto.isValidSecret(""))
        XCTAssertFalse(PairingCrypto.isValidSecret("12345"))
        XCTAssertFalse(PairingCrypto.isValidSecret("1234567"))  // neither 6-digit PIN nor >=12 passphrase
        XCTAssertFalse(PairingCrypto.isValidSecret("short-pass"))
        XCTAssertFalse(PairingCrypto.isValidSecret("12345678901"))
        XCTAssertFalse(PairingCrypto.isValidSecret(String(repeating: "a", count: 129)))
        XCTAssertFalse(PairingCrypto.isValidSecret("valid-prefix\nnewline"))
        XCTAssertFalse(PairingCrypto.isValidSecret("valid-prefix\0nul"))
        XCTAssertFalse(PairingCrypto.isValidSecret("١٢٣٤٥٦"))  // non-ASCII 6 digits rejected
    }

    func testWanFpsAndBitrateValidation() throws {
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 15, bitrateKbps: 500).validated())
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 30, bitrateKbps: 1_000).validated())
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 60, bitrateKbps: 6_000).validated())
        XCTAssertNoThrow(try UpdateParamsPayload(fps: 60, bitrateKbps: 12_000).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 10, bitrateKbps: 500).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 45, bitrateKbps: 1_000).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 15, bitrateKbps: 499).validated())
        XCTAssertThrowsError(try UpdateParamsPayload(fps: 60, bitrateKbps: 12_001).validated())
    }

    func testAddressClassificationAndNormalization() {
        XCTAssertEqual(AddressClassifier.normalizeHost("  [fd00::1]  "), "fd00::1")
        XCTAssertEqual(AddressClassifier.normalizeHost("192.168.1.7"), "192.168.1.7")

        XCTAssertEqual(AddressClassifier.classify(interface: "en0", address: "192.168.1.7"), .lan)
        XCTAssertEqual(AddressClassifier.classify(interface: "en0", address: "10.0.0.4"), .lan)
        XCTAssertEqual(AddressClassifier.classify(interface: "en0", address: "172.16.5.2"), .lan)
        XCTAssertEqual(AddressClassifier.classify(interface: "en0", address: "fe80::1234"), .lan)

        XCTAssertEqual(AddressClassifier.classify(interface: "utun3", address: "10.147.17.5"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: "zt0", address: "192.168.192.10"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: "feth1234", address: "10.244.1.2"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "100.64.0.1"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "100.127.255.254"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "fd12:3456::1"), .vpn)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "fc00::1"), .vpn)

        XCTAssertEqual(AddressClassifier.classify(interface: "lo0", address: "127.0.0.1"), .loopback)
        XCTAssertEqual(AddressClassifier.classify(interface: "lo0", address: "::1"), .loopback)

        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "1.1.1.1"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "203.0.113.5"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "100.63.255.255"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "100.128.0.1"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "172.32.0.1"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "2404:c0:2c23::1"), .publicAddr)
        XCTAssertEqual(AddressClassifier.classify(interface: nil, address: "macbook.local"), .hostname)

        XCTAssertTrue(AddressClassifier.isPrivateOrOverlay("192.168.1.7"))
        XCTAssertTrue(AddressClassifier.isPrivateOrOverlay("100.100.50.2"))
        XCTAssertTrue(AddressClassifier.isPrivateOrOverlay("[fd12::1]"))
        XCTAssertTrue(AddressClassifier.isPrivateOrOverlay("fe80::1"))
        XCTAssertTrue(AddressClassifier.isPrivateOrOverlay("macbook.local"))
        XCTAssertFalse(AddressClassifier.isPrivateOrOverlay("1.1.1.1"))
        XCTAssertFalse(AddressClassifier.isPrivateOrOverlay("203.0.113.5"))
        XCTAssertFalse(AddressClassifier.isPrivateOrOverlay("2404:c0:2c23::1"))
    }

    func testRemotePolicyAdjustsTimeoutsInflightAndRateLimits() {
        let lan = RemotePolicy.forMode(remote: false)
        XCTAssertEqual(lan.staleAfterNs, 8_000_000_000)
        XCTAssertEqual(lan.handshakeTimeoutNs, 10_000_000_000)
        XCTAssertEqual(lan.maxTcpInflightBytes, 96 * 1_024)
        XCTAssertEqual(lan.maxTcpAudioInflightBytes, 112 * 1_024)
        XCTAssertEqual(lan.authMaxFailures, 5)
        XCTAssertEqual(lan.authCooldownMs, 30_000)

        let wan = RemotePolicy.forMode(remote: true)
        XCTAssertEqual(wan.staleAfterNs, 12_000_000_000)
        XCTAssertEqual(wan.handshakeTimeoutNs, 20_000_000_000)
        XCTAssertEqual(wan.maxTcpInflightBytes, 192 * 1_024)
        XCTAssertEqual(wan.maxTcpAudioInflightBytes, 208 * 1_024)
        XCTAssertEqual(wan.authMaxFailures, 3)
        XCTAssertEqual(wan.authCooldownMs, 120_000)
    }
}
