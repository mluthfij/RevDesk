import XCTest
@testable import RevDeskCore

final class CameraProtocolTests: XCTestCase {
    func testCameraRequestRoundTrip() throws {
        let request = CameraRequestPayload(enabled: true, facing: .back, shortSide: 1080, fps: 24, bitrateKbps: 4_000)
        let data = request.encode()
        XCTAssertEqual(data.count, CameraRequestPayload.size)
        XCTAssertEqual(try CameraRequestPayload.decode(data), request)
        XCTAssertThrowsError(try CameraRequestPayload.decode(Data([2, 0, 0, 0, 0, 0, 0])))
    }

    func testCameraStatusRoundTripAndShortForm() throws {
        let status = CameraStatusPayload(state: .active, facing: .front, width: 1280, height: 720, rotationDegrees: 270)
        let data = status.encode()
        XCTAssertEqual(data.count, CameraStatusPayload.size)
        XCTAssertEqual(try CameraStatusPayload.decode(data), status)
        XCTAssertEqual(try CameraStatusPayload.decode(Data([2])), CameraStatusPayload(state: .denied))
        XCTAssertEqual(CameraStatusPayload(state: .active, rotationDegrees: -90).rotationDegrees, 270)
    }

    func testCameraFrameRoundTrip() throws {
        let frame = CameraFramePayload(flags: CameraFramePayload.flagKeyframe, ptsUs: 123_456_789,
                                       annexB: Data([0, 0, 0, 1, 0x65, 0xAA]))
        let decoded = try CameraFramePayload.decode(frame.encode())
        XCTAssertEqual(decoded, frame)
        XCTAssertTrue(decoded.isKeyframe)
        XCTAssertEqual(ControlFrame.maxPayload(for: .cameraFrame), CameraFramePayload.maxSize)
    }

    func testHelloExtendedCapabilitiesFollowIdentity() throws {
        let hello = HelloPayload(udpPort: 1, width: 2, height: 3, fps: 30, bitrateKbps: 4, transport: .tcp,
                                 capabilities: [.microphone])
        let identity = HelloIdentity(deviceId: Data(repeating: 7, count: 16), name: "MatePad")
        var data = hello.encode() + identity.encode()
        XCTAssertEqual(try HelloPayload.decode(data).capabilitiesExt, [])
        data.append(ClientCapabilitiesExt.camera.rawValue)
        let decoded = try HelloPayload.decode(data)
        XCTAssertEqual(decoded.capabilitiesExt, [.camera])
        XCTAssertEqual(decoded.capabilities, [.microphone])
        XCTAssertEqual(HelloIdentity.decode(helloPayload: data), identity)
    }
}
