// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "TurnScope",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild).
    // iOS 18 / macOS 15 is the floor because the core uses `Synchronization.Mutex`.
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "TurnScope", targets: ["TurnScope"]),
        .library(name: "TurnScopeUI", targets: ["TurnScopeUI"]),
    ],
    targets: [
        .target(name: "TurnScope"),
        .target(name: "TurnScopeUI", dependencies: ["TurnScope"]),
        .testTarget(name: "TurnScopeTests", dependencies: ["TurnScope"]),
        .testTarget(name: "TurnScopeUITests", dependencies: ["TurnScopeUI", "TurnScope"]),
    ]
)
