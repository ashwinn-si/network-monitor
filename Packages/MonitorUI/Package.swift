// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "MonitorUI", platforms: [.macOS(.v15)],
    products: [.library(name: "MonitorUI", targets: ["MonitorUI"])],
    dependencies: [.package(path: "../Core")],
    targets: [
        .target(name: "MonitorUI", dependencies: ["Core"]),
        // Runs the interface with the mock API. `swift run MonitorPreview`, or
        // `swift run MonitorPreview --snapshot <folder>` to write PNGs and quit.
        .executableTarget(name: "MonitorPreview", dependencies: ["MonitorUI", "Core"]),
        .testTarget(name: "MonitorUITests", dependencies: ["MonitorUI", "Core"]),
    ]
)
