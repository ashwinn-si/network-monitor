// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "NetworkMonitor", platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../Packages/Core"), .package(path: "../Packages/Engine"),
        .package(path: "../Packages/MacSystem"), .package(path: "../Packages/MonitorUI"),
    ],
    targets: [.executableTarget(name: "NetworkMonitor", dependencies: ["Core", "Engine", "MacSystem", "MonitorUI"])]
)
