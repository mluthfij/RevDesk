// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RevDeskHost",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "RevDeskCore", targets: ["RevDeskCore"]),
        .library(name: "RevDeskHostLib", targets: ["RevDeskHostLib"]),
        .executable(name: "revdesk-host", targets: ["RevDeskHost"]),
        .executable(name: "RevDeskApp", targets: ["RevDeskApp"]),
    ],
    targets: [
        // Pure, unit-testable protocol / crypto / bitstream logic (no capture, no sockets).
        .target(
            name: "RevDeskCore",
            path: "Sources/RevDeskCore"
        ),
        // Objective-C shim over the private CGVirtualDisplay API (runtime lookups only).
        .target(
            name: "RevDeskVirtualDisplay",
            path: "Sources/RevDeskVirtualDisplay",
            linkerSettings: [.linkedFramework("CoreGraphics")]
        ),
        // forkpty() for the tablet's terminal: the child side must not run Swift.
        .target(
            name: "RevDeskPty",
            path: "Sources/RevDeskPty"
        ),
        // Shared host runtime (virtual display, capture, encoder, network, touch injector).
        .target(
            name: "RevDeskHostLib",
            dependencies: ["RevDeskCore", "RevDeskVirtualDisplay", "RevDeskPty"],
            path: "Sources/RevDeskHostLib"
        ),
        .executableTarget(
            name: "RevDeskHost",
            dependencies: ["RevDeskCore", "RevDeskHostLib"],
            path: "Sources/RevDeskHost"
        ),
        .executableTarget(
            name: "RevDeskApp",
            dependencies: ["RevDeskCore", "RevDeskHostLib"],
            path: "Sources/RevDeskApp"
        ),
        .testTarget(
            name: "RevDeskHostLibTests",
            dependencies: ["RevDeskHostLib", "RevDeskCore"],
            path: "Tests/RevDeskHostLibTests"
        ),
        .testTarget(
            name: "RevDeskCoreTests",
            dependencies: ["RevDeskCore"],
            path: "Tests/RevDeskCoreTests"
        ),
    ],
    // Swift 5 language mode: VideoToolbox / ScreenCaptureKit / Network callbacks are
    // queue-confined by design; strict Swift 6 isolation checking adds noise, not safety, here.
    swiftLanguageModes: [.v5]
)
