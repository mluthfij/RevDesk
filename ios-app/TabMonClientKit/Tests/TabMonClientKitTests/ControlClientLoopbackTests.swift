import Darwin
import Foundation
import RevDeskCore
import XCTest
@testable import TabMonClientKit

/// A one-connection stand-in for the Mac host on 127.0.0.1, speaking the v1 handshake.
private final class FakeHost {
    let port: UInt16
    let pin: String
    let hostId = Data(repeating: 0x42, count: 16)
    private let listenFd: Int32
    private(set) var hello: Data?
    private(set) var received: [ControlFrame] = []
    private let lock = NSLock()

    init(pin: String) throws {
        self.pin = pin
        let listenFd = socket(AF_INET, SOCK_STREAM, 0)
        self.listenFd = listenFd
        var one: Int32 = 1
        setsockopt(listenFd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listenFd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        listen(listenFd, 1)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listenFd, $0, &len) }
        }
        port = UInt16(bigEndian: addr.sin_port)
    }

    deinit { close(listenFd) }

    var frames: [ControlFrame] { lock.withLock { received } }

    /// Serves one client: handshake, then records frames until it goes away.
    func serve(pairingStatus: PairingStatus = .newlyPaired) {
        Thread.detachNewThread { [self] in
            let fd = accept(listenFd, nil, nil)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var buffer = Data()
            func nextFrame() -> ControlFrame? {
                while true {
                    if let (frame, used) = try? ControlFrame.decode(from: buffer) {
                        buffer = buffer.subdata(in: used..<buffer.count)
                        return frame
                    }
                    var chunk = [UInt8](repeating: 0, count: 4_096)
                    let n = recv(fd, &chunk, chunk.count, 0)
                    if n <= 0 { return nil }
                    buffer.append(contentsOf: chunk[0..<n])
                }
            }
            func send(_ type: ControlMessageType, _ payload: Data) {
                let bytes = [UInt8](ControlFrame(type: type, payload: payload).encode())
                _ = Darwin.send(fd, bytes, bytes.count, 0)
            }
            guard let hello = nextFrame(), hello.type == .hello else { return }
            self.hello = hello.payload
            let nonce = Data(repeating: 7, count: 32)
            let pairing = HelloIdentity.decode(helloPayload: hello.payload) != nil
            send(.challenge, pairing ? PairingChallenge(nonce: nonce, knownDevice: false, hostId: hostId).encode() : nonce)
            guard let proof = nextFrame(), proof.type == .authProof else { return }
            guard PairingCrypto.verifyProof(pin: pin, nonce: nonce, proof: proof.payload) else {
                send(.authFail, Data([AuthFailReason.badPin.rawValue]))
                return
            }
            var ok = AuthOkPayload(sessionId: 99, width: 1_280, height: 800, fps: 60, transport: .tcp,
                                   inputState: .active, audioState: .off).encode()
            if pairing { ok.append(AuthOkPairing(status: pairingStatus, hostId: hostId, hostName: "Test Mac").encode()) }
            send(.authOk, ok)
            while let frame = nextFrame() {
                lock.withLock { received.append(frame) }
                if frame.type == .ping { send(.pong, frame.payload) }
            }
        }
    }
}

private final class Keys: PairingKeyStore {
    let deviceId = Data(repeating: 1, count: 16)
    let deviceName = "Test iPad"
    var stored: [Data: Data] = [:]
    var lastStatus: PairingStatus?

    func key(forHost hostId: Data) -> Data? { stored[hostId] }
    func paired(hostId: Data, hostName: String, deviceKey: Data) { stored[hostId] = deviceKey }
    func forgotten(hostId: Data) { stored[hostId] = nil }
    func authenticated(hostId: Data, hostName: String, status: PairingStatus) { lastStatus = status }
}

private final class Recorder: ControlClientDelegate {
    let authenticated = XCTestExpectation(description: "authenticated")
    let fatal = XCTestExpectation(description: "fatal")
    var session: AuthOkPayload?
    var fatalReason: AuthFailReason?

    func controlClient(_ client: ControlClient, stateChanged state: ControlClient.State, detail: String) {}
    func controlClient(_ client: ControlClient, authenticated session: AuthOkPayload, hostAddress: String?) {
        self.session = session
        authenticated.fulfill()
    }
    func controlClient(_ client: ControlClient, videoConfig: VideoConfigPayload) {}
    func controlClient(_ client: ControlClient, tcpVideoFrame data: Data, seq: UInt32, ptsUs: UInt64, keyframe: Bool) {}
    func controlClient(_ client: ControlClient, rttMs: Int) {}
    func controlClient(_ client: ControlClient, fatalError reason: AuthFailReason?, message: String) {
        fatalReason = reason
        fatal.fulfill()
    }
}

final class ControlClientLoopbackTests: XCTestCase {
    private func options(port: UInt16, secret: String) -> ControlClient.Options {
        ControlClient.Options(
            routes: [ControlClient.Route(endpoint: Endpoint(host: "127.0.0.1", port: port), tcp: true, remote: false)],
            secret: secret, udpPort: 0, width: 1_280, height: 800, fps: 60, bitrateKbps: 2_500,
            capabilities: [.touchInput, .audio])
    }

    func testPinHandshakeAndPairing() throws {
        let host = try FakeHost(pin: "123456")
        host.serve()
        let keys = Keys()
        let client = ControlClient()
        client.pairingKeys = keys
        let recorder = Recorder()
        try client.connect(options(port: host.port, secret: "123456"), delegate: recorder)
        wait(for: [recorder.authenticated], timeout: 5)
        XCTAssertEqual(recorder.session?.sessionId, 99)
        XCTAssertEqual(keys.lastStatus, .newlyPaired)
        let expectedKey = DevicePairing.deriveDeviceKey(secret: "123456", nonce: Data(repeating: 7, count: 32),
                                                        deviceId: keys.deviceId, hostId: host.hostId)
        XCTAssertEqual(keys.stored[host.hostId], expectedKey)
        let hello = try XCTUnwrap(host.hello)
        let decoded = try HelloPayload.decode(hello)
        XCTAssertTrue(decoded.capabilities.contains(.pairing))
        XCTAssertEqual(decoded.transport, .tcp)

        client.sendText("halo", submitEnter: true)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline && !host.frames.contains(where: { $0.type == .inputText }) { usleep(20_000) }
        XCTAssertTrue(host.frames.contains(where: { $0.type == .inputText }))
        client.disconnect()
    }

    func testWrongPinIsFatal() throws {
        let host = try FakeHost(pin: "123456")
        host.serve()
        let client = ControlClient()
        let recorder = Recorder()
        try client.connect(options(port: host.port, secret: "000000"), delegate: recorder)
        wait(for: [recorder.fatal], timeout: 5)
        XCTAssertEqual(recorder.fatalReason, .badPin)
    }

    func testInvalidSecretIsRejectedUpFront() {
        let client = ControlClient()
        XCTAssertThrowsError(try client.connect(options(port: 1, secret: "12"), delegate: Recorder()))
    }
}
