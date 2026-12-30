// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GateBenchmark",
    platforms: [.macOS(.v26)],
    dependencies: [.package(name: "SpeakWay", path: "../..")],
    targets: [
        .executableTarget(name: "GateBenchmark", dependencies: [.product(name: "SpeakWayCore", package: "SpeakWay")])
    ],
    swiftLanguageModes: [.v5]
)
