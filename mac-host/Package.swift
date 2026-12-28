// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TabMonHost",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TabMonCore", targets: ["TabMonCore"]),
        .library(name: "TabMonHostLib", targets: ["TabMonHostLib"]),
        .executable(name: "tabmon-host", targets: ["TabMonHost"]),
        .executable(name: "TabMonApp", targets: ["TabMonApp"]),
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
        // forkpty() for the tablet's terminal: the child side must not run Swift.
        .target(
            name: "TabMonPty",
            path: "Sources/TabMonPty"
        ),
        // Shared host runtime (virtual display, capture, encoder, network, touch injector).
        .target(
            name: "TabMonHostLib",
            dependencies: ["TabMonCore", "TabMonVirtualDisplay", "TabMonPty"],
            path: "Sources/TabMonHostLib"
        ),
        .executableTarget(
            name: "TabMonHost",
            dependencies: ["TabMonCore", "TabMonHostLib"],
            path: "Sources/TabMonHost"
        ),
        .executableTarget(
            name: "TabMonApp",
            dependencies: ["TabMonCore", "TabMonHostLib"],
            path: "Sources/TabMonApp"
        ),
        .testTarget(
            name: "TabMonHostLibTests",
            dependencies: ["TabMonHostLib", "TabMonCore"],
            path: "Tests/TabMonHostLibTests"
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
