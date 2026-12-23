// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TabMonHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TabMonCore", targets: ["TabMonCore"]),
        .executable(name: "tabmon-host", targets: ["TabMonHost"]),
    ],
    targets: [
        // Pure, unit-testable protocol / crypto / bitstream logic (no capture, no sockets).
        .target(
            name: "TabMonCore",
            path: "Sources/TabMonCore"
        ),
        // Objective-C shim over the private CGVirtualDisplay API (runtime lookups only).
        .target(
            name: "TabMonVirtualDisplay",
            path: "Sources/TabMonVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        .executableTarget(
            name: "TabMonHost",
            dependencies: ["TabMonCore", "TabMonVirtualDisplay"],
            path: "Sources/TabMonHost"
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
