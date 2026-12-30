// swift-tools-version: 6.0
import PackageDescription

let nio: [Target.Dependency] = [
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOTLS", package: "swift-nio"),
    .product(name: "NIOSSL", package: "swift-nio-ssl"),
    .product(name: "X509", package: "swift-certificates"),
    .product(name: "SwiftASN1", package: "swift-asn1"),
    .product(name: "Crypto", package: "swift-crypto"),
]

let package = Package(
    name: "Engine", platforms: [.macOS(.v15)],
    products: [.library(name: "Engine", targets: ["Engine"])],
    dependencies: [
        .package(path: "../Core"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.39.1"),
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.23.1"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.8.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
    ],
    targets: [
        .target(name: "Engine", dependencies: ["Core"] + nio),
        .testTarget(name: "EngineTests", dependencies: ["Engine", "Core"] + nio),
    ]
)
