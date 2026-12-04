// swift-tools-version: 6.0
import PackageDescription

let swift5: [SwiftSetting] = [.swiftLanguageMode(.v5)]
let package = Package(
    name: "AgentKit",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AgentKitExample", targets: ["AgentKitExample"]),
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "AgentRuntime", targets: ["AgentRuntime"]),
        .library(name: "AgentUI", targets: ["AgentUI"]),
        .library(name: "AgentKit", targets: ["AgentKit"]),
    ],
    dependencies: [.package(url: "https://github.com/hugocxl/icons.git", from: "1.0.0")],
    targets: [
        .executableTarget(name: "AgentKitExample", dependencies: ["AgentKit"], path: "Examples/ConversationApp", swiftSettings: swift5),
        .target(name: "AgentCore", resources: [.copy("Resources/Themes")], swiftSettings: swift5),
        .target(name: "AgentRuntime", dependencies: ["AgentCore"], swiftSettings: swift5),
        .target(name: "AgentUI", dependencies: ["AgentCore", .product(name: "Icons", package: "icons")], resources: [.copy("Resources/TabIcons")], swiftSettings: swift5),
        .target(name: "AgentKit", dependencies: ["AgentCore", "AgentRuntime", "AgentUI"], swiftSettings: swift5),
        .testTarget(name: "AgentCoreTests", dependencies: ["AgentCore"], swiftSettings: swift5),
        .testTarget(name: "AgentRuntimeTests", dependencies: ["AgentRuntime", "AgentCore"], resources: [.copy("Fixtures")], swiftSettings: swift5),
        .testTarget(name: "AgentUITests", dependencies: ["AgentUI", "AgentCore", "AgentRuntime"], swiftSettings: swift5),
        .testTarget(name: "AgentKitTests", dependencies: ["AgentKit"], swiftSettings: swift5),
    ]
)
