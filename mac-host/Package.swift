// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TabMonHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TabMonCore", targets: ["TabMonCore"]),
    ],
    targets: [
        // Pure, unit-testable protocol / crypto / bitstream logic (no capture, no sockets).
        .target(
            name: "TabMonCore",
            path: "Sources/TabMonCore"
        ),
        .testTarget(
            name: "TabMonCoreTests",
            dependencies: ["TabMonCore"],
            path: "Tests/TabMonCoreTests"
        ),
    ],
    // Swift 5 language mode: VideoToolbox / ScreenCaptureKit / Network callbacks are
    // queue-confined by design; strict Swift 6 isolation checking adds noise, not safety, here.
    swiftLanguageModes: [.v5]
)
