// swift-tools-version: 6.0
import PackageDescription

// End-to-end check: real proxy, real Chrome, real extension, real sites. Run with `./run.sh`.
let package = Package(
    name: "E2E", platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../Core"), .package(path: "../Engine"), .package(path: "../MacSystem")],
    targets: [
        .executableTarget(name: "E2E", dependencies: ["Core", "Engine", "MacSystem"], exclude: ["site.js"],
                          swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
