// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "MacSystem", platforms: [.macOS(.v15)],
    products: [.library(name: "MacSystem", targets: ["MacSystem"])],
    dependencies: [.package(path: "../Core")],
    targets: [
        .target(name: "MacSystem", dependencies: ["Core"]),
        // Test only: a stand-in for the app that the tests can force-kill. Uses a fake networksetup.
        .executableTarget(name: "CrashHelper", dependencies: ["MacSystem"], path: "Tests/CrashHelper"),
        .testTarget(name: "MacSystemTests", dependencies: ["MacSystem", "CrashHelper", "Core"]),
    ]
)
