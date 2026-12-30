// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SpeakWay",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "SpeakWay", targets: ["SpeakWay"]),
        .library(name: "SpeakWayCore", targets: ["SpeakWayCore"]) // Used by scripts/gate-benchmark.
    ],
    targets: [
        .target(name: "SpeakWayCore"),
        .executableTarget(name: "SpeakWay", dependencies: ["SpeakWayCore"]),
        .testTarget(name: "SpeakWayCoreTests", dependencies: ["SpeakWayCore", "SpeakWay"])
    ],
    swiftLanguageModes: [.v5]
)
