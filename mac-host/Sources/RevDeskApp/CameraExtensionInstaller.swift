import AppKit
import SystemExtensions

/// Installs "RevDesk Camera", the camera extension inside RevDesk.app, through macOS' system extension
/// flow. The first time, the user allows it in System Settings → General → Login Items & Extensions
/// → Camera Extensions. Asking again when it is already current is harmless.
final class CameraExtensionInstaller: NSObject, OSSystemExtensionRequestDelegate {
    enum State: Equatable {
        /// This RevDesk.app was built without the extension: no paid Apple Developer team signed it.
        case notBundled
        /// macOS installs system extensions only from apps in /Applications.
        case notInApplications
        case idle
        case installing
        case needsApproval
        case installed
        case failed(String)
    }

    static let identifier = "com.revdesk.host.camera"

    private(set) var state: State
    var onChange: (() -> Void)?

    override init() {
        state = !Self.bundled ? .notBundled : Self.inApplications ? .idle : .notInApplications
        super.init()
    }

    private static var bundled: Bool {
        let path = "Contents/Library/SystemExtensions/\(identifier).systemextension"
        return FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent(path).path)
    }

    private static var inApplications: Bool {
        Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications"
    }

    /// Installs or updates the extension (once per launch, or again after a failure).
    func activate() {
        switch state {
        case .idle, .failed: break
        default: return
        }
        set(.installing)
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: Self.identifier,
                                                                 queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func set(_ new: State) {
        guard new != state else { return }
        state = new
        onChange?()
    }

    // MARK: - OSSystemExtensionRequestDelegate

    func request(_ request: OSSystemExtensionRequest,
                 actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        set(.needsApproval)
    }

    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        set(result == .completed ? .installed : .failed("aktif setelah Mac dinyalakan ulang"))
    }

    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        let code = (error as NSError).domain == OSSystemExtensionErrorDomain
            ? OSSystemExtensionError.Code(rawValue: (error as NSError).code) : nil
        switch code {
        case .unsupportedParentBundleLocation: set(.notInApplications)
        case .missingEntitlement, .codeSignatureInvalid, .validationFailed:
            set(.failed("tanda tangan RevDesk tidak memuat izin System Extension"))
        default: set(.failed(error.localizedDescription))
        }
    }
}
