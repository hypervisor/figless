// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "figless",
    platforms: [.macOS(.v13)],
    // Swift 5 language mode: the app is a small amount of AppKit-adjacent code
    // with explicit locking, and Swift 6's actor isolation rules would mean
    // restructuring it for no behavioural gain. Tools version 6 is here for
    // swift-testing, not the language mode.
    
    products: [
        .executable(name: "figless-app", targets: ["FiglessApp"]),
        .executable(name: "figless", targets: ["FiglessCLI"]),
        .library(name: "FiglessKit", targets: ["FiglessKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.28.0"),
    ],
    targets: [
        .target(
            name: "FiglessProto",
            dependencies: [.product(name: "SwiftProtobuf", package: "swift-protobuf")]
        ),
        // Types and helpers shared by the app and the CLI. No AppKit, so it
        // stays testable without a window server.
        .target(
            name: "FiglessCore",
            dependencies: ["FiglessProto"]
        ),
        // The app's behaviour: window placement, edit-buffer handling, API
        // dispatch, generator execution. Split out from the executable so the
        // logic is reachable from tests.
        .target(
            name: "FiglessKit",
            dependencies: ["FiglessCore", "FiglessProto"]
        ),
        .executableTarget(
            name: "FiglessApp",
            dependencies: ["FiglessKit", "FiglessCore", "FiglessProto"]
        ),
        .executableTarget(
            name: "FiglessCLI",
            dependencies: ["FiglessCore"]
        ),
        .testTarget(
            name: "FiglessKitTests",
            dependencies: ["FiglessKit", "FiglessCore", "FiglessProto"]
        ),
        .testTarget(
            name: "FiglessCoreTests",
            dependencies: ["FiglessCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
