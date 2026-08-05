// swift-tools-version: 6.0

import Foundation
import PackageDescription

func selectedDeveloperDirectory() -> String? {
    for variable in ["BRIDGE_DEVELOPER_DIR", "DEVELOPER_DIR"] {
        if let value = Context.environment[variable], !value.isEmpty {
            return value
        }
    }

    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
    process.arguments = ["-p"]
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice

    do {
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let value = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    } catch {
        return nil
    }
}

let testingInteropLinkerSettings: [LinkerSetting] = {
    guard let developerDirectory = selectedDeveloperDirectory() else { return [] }
    let libraryDirectory = "\(developerDirectory)/Library/Developer/usr/lib"
    let library = "\(libraryDirectory)/lib_TestingInterop.dylib"
    guard FileManager.default.fileExists(atPath: library) else { return [] }

    return [
        .unsafeFlags([
            "-L", libraryDirectory,
            "-Xlinker", "-rpath",
            "-Xlinker", libraryDirectory
        ])
    ]
}()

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
            linkerSettings: testingInteropLinkerSettings
        )
    ]
)
