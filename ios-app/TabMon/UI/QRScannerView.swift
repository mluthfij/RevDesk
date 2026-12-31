import AVFoundation
import SwiftUI
import UIKit

/// The back camera, looking for the `revdesk://connect?…` pairing code shown by the host.
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Bool

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Bool)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private let status = UILabel()
        private var done = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            status.textColor = .white
            status.numberOfLines = 0
            status.textAlignment = .center
            status.text = "Point the camera at the pairing QR code in RevDesk on your computer."
            status.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(status)
            NSLayoutConstraint.activate([
                status.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
                status.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
                status.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -24),
            ])
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.configure() } else {
                        self.status.text = "Camera permission denied. Allow camera access for RevDesk in Settings."
                    }
                }
            }
        }

        private func configure() {
            guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                    ?? AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                status.text = "This device has no available camera."
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.insertSublayer(layer, at: 0)
            preview = layer
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
            if let connection = preview?.connection, let scene = view.window?.windowScene {
                let angle: CGFloat
                switch scene.interfaceOrientation {
                case .landscapeLeft: angle = 180
                case .landscapeRight: angle = 0
                case .portraitUpsideDown: angle = 270
                default: angle = 90
                }
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            DispatchQueue.global(qos: .userInitiated).async { self.session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done else { return }
            for case let code as AVMetadataMachineReadableCodeObject in objects {
                guard let text = code.stringValue else { continue }
                if onCode?(text) == true {
                    done = true
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                    return
                }
                status.text = "This is not a valid RevDesk pairing QR code."
            }
        }
    }
}
