// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "DeskBridge",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BridgeCore"),
        .executableTarget(name: "DeskBridge", dependencies: ["BridgeCore"]),
        .executableTarget(name: "BridgeTestServer", dependencies: ["BridgeCore"]),
        .testTarget(name: "BridgeCoreTests", dependencies: ["BridgeCore"]),
    ],
    swiftLanguageModes: [.v5]
)
