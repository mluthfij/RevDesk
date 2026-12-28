import XCTest
@testable import RevDeskCore

final class ClipboardProtocolTests: XCTestCase {
    func testMessageTypesAndCapabilityMatchTheTablet() {
        // android-app/.../Protocol.java: MSG_CLIPBOARD_STATUS, MSG_CLIPBOARD_DATA, CAPX_CLIPBOARD.
        XCTAssertEqual(ControlMessageType.clipboardStatus.rawValue, 0x2D)
        XCTAssertEqual(ControlMessageType.clipboardData.rawValue, 0x2E)
        XCTAssertEqual(ClientCapabilitiesExt.clipboard.rawValue, 4)
    }

    func testStatusRoundTripAndUnknownBits() throws {
        XCTAssertEqual(ClipboardStatusPayload(fromTablet: true).encode(), Data([1]))
        XCTAssertEqual(ClipboardStatusPayload(fromTablet: false).encode(), Data([0]))
        XCTAssertEqual(try ClipboardStatusPayload.decode(Data([1])), ClipboardStatusPayload(fromTablet: true))
        // A later host may set more bits; this one only reads its own.
        XCTAssertEqual(try ClipboardStatusPayload.decode(Data([0xFE])), ClipboardStatusPayload(fromTablet: false))
        XCTAssertThrowsError(try ClipboardStatusPayload.decode(Data()))
    }

    func testTextRoundTripKeepsEveryCharacter() throws {
        let text = "Halo Mac 👋🏽\nbaris dua\t— é ü 漢字"
        let payload = ClipboardDataPayload(text: text)
        let data = payload.encode()
        XCTAssertEqual(data.first, ClipboardDataPayload.kindText)
        XCTAssertEqual(data.dropFirst(), Data(text.utf8))
        let decoded = try ClipboardDataPayload.decode(data)
        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(decoded.text, text)
    }

    func testUnknownKindAndBadUtf8HaveNoText() throws {
        let image = try ClipboardDataPayload.decode(Data([2, 0x89, 0x50, 0x4E, 0x47]))
        XCTAssertEqual(image.kind, 2)
        XCTAssertNil(image.text)
        XCTAssertNil(try ClipboardDataPayload.decode(Data([1, 0xFF, 0xFE])).text)
        XCTAssertEqual(try ClipboardDataPayload.decode(Data([1])).text, "")
        XCTAssertThrowsError(try ClipboardDataPayload.decode(Data()))
    }

    func testLargestTextFitsOneControlMessage() throws {
        let text = String(repeating: "a", count: ClipboardDataPayload.maxContentBytes)
        let frame = ControlFrame(type: .clipboardData, payload: ClipboardDataPayload(text: text).encode())
        XCTAssertEqual(frame.payload.count, ControlFrame.maxPayload(for: .clipboardData))
        let bytes = frame.encode()
        XCTAssertEqual(bytes.count, ProtocolConstants.tcpHeaderSize + ProtocolConstants.maxTcpPayload)
    }

    func testHelloCarriesTheClipboardCapabilityAfterTheIdentity() throws {
        let hello = HelloPayload(udpPort: 1, width: 2, height: 3, fps: 30, bitrateKbps: 4, transport: .tcp)
        let identity = HelloIdentity(deviceId: Data(repeating: 9, count: 16), name: "MatePad")
        var data = hello.encode() + identity.encode()
        data.append(ClientCapabilitiesExt([.camera, .remoteAccess, .clipboard]).rawValue)
        XCTAssertEqual(try HelloPayload.decode(data).capabilitiesExt, [.camera, .remoteAccess, .clipboard])
    }
}
