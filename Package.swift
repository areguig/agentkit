// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentKit",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AgentKit", targets: ["AgentKit"]),
        .library(name: "AgentKitACP", targets: ["AgentKitACP"]),
    ],
    targets: [
        .target(name: "AgentKit"),
        .target(name: "AgentKitACP", dependencies: ["AgentKit"]),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"]),
        .testTarget(name: "AgentKitACPTests", dependencies: ["AgentKitACP", "AgentKit"]),
    ]
)
