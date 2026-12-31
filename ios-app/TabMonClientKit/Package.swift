// swift-tools-version: 6.0
import PackageDescription

// The iPad / iPhone client's logic without UIKit: networking, frame reassembly, touch gestures and
// key mapping. It builds for macOS too, so its tests run with `swift test` on the Mac.
let package = Package(
    name: "TabMonClientKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "TabMonClientKit", targets: ["TabMonClientKit"]),
    ],
    dependencies: [
        .package(name: "RevDeskHost", path: "../../mac-host"),
    ],
    targets: [
        .target(
            name: "TabMonClientKit",
            dependencies: [.product(name: "RevDeskCore", package: "RevDeskHost")],
            path: "Sources/TabMonClientKit"
        ),
        .testTarget(
            name: "TabMonClientKitTests",
            dependencies: ["TabMonClientKit", .product(name: "RevDeskCore", package: "RevDeskHost")],
            path: "Tests/TabMonClientKitTests"
        ),
    ],
    // Same as the host: socket and VideoToolbox callbacks are queue-confined by design.
    swiftLanguageModes: [.v5]
)
