import Foundation

package struct RuntimePaths: Equatable, Sendable {
    package var homeDir: URL
    package var projectRoot: URL
    package var defaultCodexCwd: URL
    package var appSupportDir: URL
    package var codexAutomationsDir: URL
    package var codexSessionsDir: URL
    package var stateDir: URL
    package var tmpDir: URL
    package var logsDir: URL
    package var launchAgentsDir: URL
    package var configPath: URL
    package var statePath: URL
    package var permissionBrokerDir: URL
    package var permissionBrokerStatusPath: URL
    package var permissionBrokerEventsPath: URL
    package var helperLaunchAgentPath: URL
    package var permissionBrokerLaunchAgentPath: URL
    package var builtAppPath: URL
    package var builtHelperExecutablePath: URL
    package var builtPermissionBrokerExecutablePath: URL
    package var installedAppPath: URL
    package var installedHelperExecutablePath: URL
    package var installedPermissionBrokerExecutablePath: URL
    package var defaultMessagesDbPath: URL

    package var userInstalledAppPath: URL {
        homeDir.appendingPathComponent("Applications/MessagesCodexBridge.app")
    }

    package var runtimeMetricsDir: URL {
        stateDir.appendingPathComponent("runtime-metrics", isDirectory: true)
    }

    package var ownedArtifactRetentionReportPath: URL {
        stateDir.appendingPathComponent("owned-artifact-retention-report.json")
    }

    package static func current(projectRoot: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) -> RuntimePaths {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let root = projectRoot ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let appSupport = URL(fileURLWithPath: environment["MESSAGES_LLM_BRIDGE_HOME"] ?? home.appendingPathComponent("Library/Application Support/\(BridgeConstants.appName)").path)
        let codexHome = URL(fileURLWithPath: environment["CODEX_HOME"] ?? home.appendingPathComponent(".codex").path)
        let logs = URL(fileURLWithPath: environment["MESSAGES_LLM_BRIDGE_LOG_DIR"] ?? home.appendingPathComponent("Library/Logs/\(BridgeConstants.appName)").path)
        let launchAgents = URL(fileURLWithPath: environment["MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR"] ?? home.appendingPathComponent("Library/LaunchAgents").path)
        let state = appSupport.appendingPathComponent("state")
        return RuntimePaths(
            homeDir: home,
            projectRoot: root,
            defaultCodexCwd: root,
            appSupportDir: appSupport,
            codexAutomationsDir: codexHome.appendingPathComponent("automations"),
            codexSessionsDir: codexHome.appendingPathComponent("sessions"),
            stateDir: state,
            tmpDir: appSupport.appendingPathComponent("tmp"),
            logsDir: logs,
            launchAgentsDir: launchAgents,
            configPath: appSupport.appendingPathComponent("config.json"),
            statePath: state.appendingPathComponent("state.json"),
            permissionBrokerDir: state.appendingPathComponent("permission-broker"),
            permissionBrokerStatusPath: state.appendingPathComponent("permission-broker/status.json"),
            permissionBrokerEventsPath: state.appendingPathComponent("permission-broker/events.jsonl"),
            helperLaunchAgentPath: launchAgents.appendingPathComponent("\(BridgeConstants.helperLaunchAgentLabel).plist"),
            permissionBrokerLaunchAgentPath: launchAgents.appendingPathComponent("\(BridgeConstants.permissionBrokerLaunchAgentLabel).plist"),
            builtAppPath: root.appendingPathComponent(".build/app/MessagesCodexBridge.app"),
            builtHelperExecutablePath: root.appendingPathComponent(".build/app/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexBridgeHelper.app/Contents/MacOS/MessagesCodexBridgeHelper"),
            builtPermissionBrokerExecutablePath: root.appendingPathComponent(".build/app/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexPermissionBroker.app/Contents/MacOS/MessagesCodexPermissionBroker"),
            installedAppPath: appSupport.appendingPathComponent("Applications/MessagesCodexBridge.app"),
            installedHelperExecutablePath: appSupport.appendingPathComponent("Applications/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexBridgeHelper.app/Contents/MacOS/MessagesCodexBridgeHelper"),
            installedPermissionBrokerExecutablePath: appSupport.appendingPathComponent("Applications/MessagesCodexBridge.app/Contents/Library/LoginItems/MessagesCodexPermissionBroker.app/Contents/MacOS/MessagesCodexPermissionBroker"),
            defaultMessagesDbPath: home.appendingPathComponent("Library/Messages/chat.db")
        )
    }
}

package enum DateCodec {
    private static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    package static func iso(_ date: Date = Date()) -> String {
        formatter().string(from: date)
    }

    package static func parse(_ value: String?) -> Date? {
        guard let value else { return nil }
        return formatter().date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}
