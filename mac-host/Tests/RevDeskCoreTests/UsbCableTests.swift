import XCTest
@testable import RevDeskCore

final class UsbCableTests: XCTestCase {
    func testLoopbackHostAndPolicyKeepExistingModesUnchanged() {
        XCTAssertTrue(AddressClassifier.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(AddressClassifier.isLoopbackHost("::1"))
        XCTAssertTrue(AddressClassifier.isLoopbackHost("[::1]"))
        XCTAssertTrue(AddressClassifier.isLoopbackHost("localhost"))
        XCTAssertTrue(AddressClassifier.isLoopbackHost("LOCALHOST"))
        XCTAssertFalse(AddressClassifier.isLoopbackHost("192.168.1.10"))
        XCTAssertFalse(AddressClassifier.isLoopbackHost("10.213.157.167"))
        XCTAssertFalse(AddressClassifier.isLoopbackHost("example.com"))

        let lan = RemotePolicy.forMode(remote: false)
        XCTAssertEqual(lan.maxTcpInflightBytes, 96 * 1_024)
        XCTAssertEqual(lan.staleAfterNs, 8_000_000_000)

        let remote = RemotePolicy.forMode(remote: true)
        XCTAssertEqual(remote.maxTcpInflightBytes, 192 * 1_024)
        XCTAssertEqual(remote.staleAfterNs, 12_000_000_000)

        let usb = RemotePolicy.forLoopbackTcp()
        XCTAssertEqual(usb.maxTcpInflightBytes, 256 * 1_024)
        XCTAssertEqual(usb.maxTcpAudioInflightBytes, 272 * 1_024)
        XCTAssertEqual(usb.staleAfterNs, 4_000_000_000)
        XCTAssertEqual(usb.authMaxFailures, 5)
    }

    func testUsbQrPayloadEncodesAndRejectsNonLoopback() {
        let payload = QrPayload(mode: .usb, host: "127.0.0.1", port: 47_910, secret: "123456")
        let uri = payload.encodeURI()
        XCTAssertEqual(uri, "revdesk://connect?mode=usb&host=127.0.0.1&port=47910&secret=123456")
        XCTAssertEqual(QrPayload.decodeURI(uri!), payload)

        let v6 = QrPayload(mode: .usb, host: "[::1]", port: 47_910, secret: "654321")
        XCTAssertNotNil(v6.encodeURI())
        XCTAssertEqual(QrPayload.decodeURI(v6.encodeURI()!)?.host, "::1")

        XCTAssertNil(QrPayload(mode: .usb, host: "192.168.1.5", port: 47_910, secret: "123456").encodeURI())
        XCTAssertNil(QrPayload.decodeURI("revdesk://connect?mode=usb&host=192.168.1.5&port=47910&secret=123456"))
        XCTAssertNil(QrPayload.decodeURI("revdesk://connect?mode=usb&host=127.0.0.1&port=47910&secret=12"))
    }

    func testParseAdbDevicesAndSelection() {
        let sample = """
        List of devices attached
        emulator-5554          offline transport_id:1
        3100abc123             device usb:336592896X product:gtexsltejv model:SM_T285 device:gtexslte transport_id:2
        """
        let devices = UsbConfig.parseAdbDevices(sample)
        XCTAssertEqual(devices.count, 2)
        XCTAssertEqual(devices[0], AdbDevice(serial: "emulator-5554", state: "offline", model: nil))
        XCTAssertEqual(devices[1], AdbDevice(serial: "3100abc123", state: "device", model: "SM_T285"))

        XCTAssertEqual(UsbConfig.selectDevice(from: [], preferredSerial: nil), .waiting)
        XCTAssertEqual(
            UsbConfig.selectDevice(from: devices, preferredSerial: nil),
            .selected(devices[1])
        )
        XCTAssertEqual(
            UsbConfig.selectDevice(from: [AdbDevice(serial: "abc", state: "unauthorized", model: nil)], preferredSerial: nil),
            .unauthorized(AdbDevice(serial: "abc", state: "unauthorized", model: nil))
        )

        let multi = [
            AdbDevice(serial: "phone1", state: "device", model: "Pixel_8"),
            AdbDevice(serial: "tab1", state: "device", model: "SM_T285"),
        ]
        XCTAssertEqual(UsbConfig.selectDevice(from: multi, preferredSerial: nil), .selected(multi[1]))
        XCTAssertEqual(UsbConfig.selectDevice(from: multi, preferredSerial: "phone1"), .selected(multi[0]))
        XCTAssertEqual(UsbConfig.selectDevice(from: multi, preferredSerial: "missing"), .serialNotFound("missing"))

        let ambiguous = [
            AdbDevice(serial: "a", state: "device", model: "Pixel_7"),
            AdbDevice(serial: "b", state: "device", model: "Pixel_8"),
        ]
        XCTAssertEqual(UsbConfig.selectDevice(from: ambiguous, preferredSerial: nil), .multiple(ambiguous))
    }

    func testParseReverseList() {
        let output = """
        UsbFfs tcp:47910 tcp:47910
        UsbFfs tcp:8080 tcp:8080
        """
        XCTAssertTrue(UsbConfig.hasReverseMapping(output, port: 47_910))
        XCTAssertFalse(UsbConfig.hasReverseMapping(output, port: 47_911))
        XCTAssertFalse(UsbConfig.hasReverseMapping("UsbFfs tcp:47910 tcp:47912\n", port: 47_910))
        XCTAssertFalse(UsbConfig.hasReverseMapping("", port: 47_910))
    }
}
