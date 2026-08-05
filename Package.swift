// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MessagesCodexBridgeMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "BridgeCore", targets: ["BridgeCore"]),
        .executable(name: "MessagesCodexBridgeApp", targets: ["MessagesCodexBridgeApp"]),
        .executable(name: "MessagesCodexBridgeHelper", targets: ["MessagesCodexBridgeHelper"]),
        .executable(name: "MessagesCodexPermissionBroker", targets: ["MessagesCodexPermissionBroker"]),
        .executable(name: "codexmsgctl-swift", targets: ["codexmsgctl-swift"]),
        .executable(name: "BridgeCoreSelfTest", targets: ["BridgeCoreSelfTest"])
    ],
    dependencies: [
        .package(
            url: "https://github.com/swiftlang/swift-testing.git",
            revision: "70eff261d7f462cad1fff51e05bcc74aa0b0f420"
        )
    ],
    targets: [
        .target(name: "BridgeCore"),
        .executableTarget(
            name: "MessagesCodexBridgeApp",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ServiceManagement")]
        ),
        .executableTarget(
            name: "MessagesCodexBridgeHelper",
            dependencies: ["BridgeCore"]
        ),
        .executableTarget(
            name: "MessagesCodexPermissionBroker",
            dependencies: ["BridgeCore"],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices")]
        ),
        .executableTarget(
            name: "codexmsgctl-swift",
            dependencies: ["BridgeCore"]
        ),
        .executableTarget(
            name: "BridgeCoreSelfTest",
            dependencies: ["BridgeCore"]
        ),
        .testTarget(
            name: "BridgeCoreTests",
            dependencies: [
                "BridgeCore",
                .product(name: "Testing", package: "swift-testing")
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L", "/Library/Developer/CommandLineTools/Library/Developer/usr/lib",
                    "-Xlinker", "-rpath",
                    "-Xlinker", "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"
                ])
            ]
        )
    ]
)
