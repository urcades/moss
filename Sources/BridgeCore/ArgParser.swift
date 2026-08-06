import Foundation

/// Minimal declarative argument parsing for the control CLI.
///
/// Deliberately small (no third-party dependencies, per project policy): boolean
/// flags, valued options passed as separate tokens ("--safety standard"),
/// ordered positionals, and unknown-argument errors that name both the
/// offending token and the subcommand. Usage/help text stays with the caller.
package struct ArgParserError: Error, CustomStringConvertible, Equatable, Sendable {
    package let description: String

    package init(_ description: String) {
        self.description = description
    }
}

package struct CommandOption: Sendable {
    package let name: String
    package let takesValue: Bool

    package init(_ name: String, takesValue: Bool = false) {
        self.name = name
        self.takesValue = takesValue
    }
}

package struct CommandSpec: Sendable {
    /// Subcommand name used in error messages (e.g. "smoke").
    package let command: String
    package let options: [CommandOption]
    package let allowsPositionals: Bool

    package init(command: String, options: [CommandOption] = [], allowsPositionals: Bool = false) {
        self.command = command
        self.options = options
        self.allowsPositionals = allowsPositionals
    }

    func option(named name: String) -> CommandOption? {
        options.first { $0.name == name }
    }
}

package struct ParsedArgs: Sendable {
    package let command: String
    package var flags: Set<String> = []
    package var options: [String: String] = [:]
    package var positionals: [String] = []

    package func has(_ flag: String) -> Bool {
        flags.contains(flag)
    }

    package func value(_ option: String) -> String? {
        options[option]
    }

    package func intValue(_ option: String) throws -> Int? {
        guard let raw = options[option] else { return nil }
        guard let parsed = Int(raw) else {
            throw ArgParserError("Option '\(option)' for '\(command)' expects an integer value, got '\(raw)'.")
        }
        return parsed
    }
}

package func parseCommandArgs(_ args: [String], spec: CommandSpec) throws -> ParsedArgs {
    var parsed = ParsedArgs(command: spec.command)
    var index = args.startIndex
    while index < args.endIndex {
        let token = args[index]
        index = args.index(after: index)
        if token.hasPrefix("-"), token.count > 1 {
            guard let option = spec.option(named: token) else {
                throw ArgParserError("Unknown argument '\(token)' for '\(spec.command)'.")
            }
            if option.takesValue {
                guard index < args.endIndex else {
                    throw ArgParserError("Option '\(token)' for '\(spec.command)' requires a value.")
                }
                // First occurrence wins, matching the legacy hand-rolled parsing.
                if parsed.options[token] == nil {
                    parsed.options[token] = args[index]
                }
                index = args.index(after: index)
            } else {
                parsed.flags.insert(token)
            }
        } else {
            guard spec.allowsPositionals else {
                throw ArgParserError("Unexpected argument '\(token)' for '\(spec.command)'.")
            }
            parsed.positionals.append(token)
        }
    }
    return parsed
}

package struct ConfigureCommandResult: Sendable {
    package let config: BridgeConfig
    package let safetyProfile: SafetyProfile

    package init(config: BridgeConfig, safetyProfile: SafetyProfile) {
        self.config = config
        self.safetyProfile = safetyProfile
    }
}

internal func configureSafetyProfile(_ parsed: ParsedArgs) throws -> SafetyProfile {
    if parsed.has("--preserve-safety") {
        return .preserve
    }
    if let value = parsed.value("--safety") {
        guard let profile = SafetyProfile(rawValue: value) else {
            throw StoreError.validation("Unknown safety profile: \(value)")
        }
        return profile
    }
    if parsed.value("--codex-cwd") != nil
        || parsed.value("--automation-scan-mode") != nil
        || parsed.value("--messages-database-mode") != nil
        || parsed.value("--permission-broker-mode") != nil {
        return .preserve
    }
    return .standard
}

internal func validatedCodexCwd(_ path: String, fileManager: FileManager = .default) throws -> String {
    guard NSString(string: path).isAbsolutePath else {
        throw StoreError.validation("Codex cwd must be an absolute path: \(path)")
    }

    var isDirectory = ObjCBool(false)
    guard fileManager.fileExists(atPath: path, isDirectory: &isDirectory) else {
        throw StoreError.validation("Codex cwd does not exist: \(path)")
    }
    guard isDirectory.boolValue else {
        throw StoreError.validation("Codex cwd is not a directory: \(path)")
    }
    return path
}

@discardableResult
package func applyConfigureCommand(
    _ parsed: ParsedArgs,
    paths: RuntimePaths,
    stores: RuntimeStores
) throws -> ConfigureCommandResult {
    let profile = try configureSafetyProfile(parsed)
    let codexCwd = try parsed.value("--codex-cwd").map { try validatedCodexCwd($0) }

    try ensureRuntimeDirectories(paths)
    var config = (try? stores.config.load()) ?? defaultBridgeConfig(paths: paths)
    migrateTrustedSenders(&config)
    applySafetyProfile(profile, to: &config)
    if let codexCwd {
        config.codex.cwd = codexCwd
    }
    if let mode = parsed.value("--automation-scan-mode") {
        config.automationScanMode = mode
    }
    if let mode = parsed.value("--messages-database-mode") {
        config.messagesDatabaseMode = mode
    }
    if let mode = parsed.value("--permission-broker-mode") {
        config.permissionBrokerMode = mode
    }
    try validateConfig(config)
    try stores.config.save(config)
    return ConfigureCommandResult(config: config, safetyProfile: profile)
}

/// Argument specs for every codexmsgctl-swift (mossctl) subcommand.
package enum CodexMsgCtlSpec {
    package static let install = CommandSpec(
        command: "install",
        options: [CommandOption("--probe-computer-use")]
    )
    package static let start = CommandSpec(command: "start")
    package static let stop = CommandSpec(
        command: "stop",
        options: [CommandOption("--remove-plist")]
    )
    package static let repair = CommandSpec(
        command: "repair",
        options: [
            CommandOption("--dry-run"),
            CommandOption("--no-replay"),
            CommandOption("--max-replay", takesValue: true)
        ]
    )
    package static let status = CommandSpec(command: "status")
    package static let configure = CommandSpec(
        command: "configure",
        options: [
            CommandOption("--help"),
            CommandOption("-h"),
            CommandOption("--preserve-safety"),
            CommandOption("--safety", takesValue: true),
            CommandOption("--codex-cwd", takesValue: true),
            CommandOption("--automation-scan-mode", takesValue: true),
            CommandOption("--messages-database-mode", takesValue: true),
            CommandOption("--permission-broker-mode", takesValue: true)
        ]
    )
    package static let doctor = CommandSpec(
        command: "doctor",
        options: [CommandOption("--probe-computer-use")]
    )
    package static let gates = CommandSpec(
        command: "gates",
        options: [
            CommandOption("--strict"),
            CommandOption("--service", takesValue: true)
        ]
    )
    package static let trustedGates = CommandSpec(
        command: "trusted-gates",
        options: [
            CommandOption("--runbook"),
            CommandOption("--recipient", takesValue: true),
            CommandOption("--service", takesValue: true)
        ]
    )
    package static let smoke = CommandSpec(
        command: "smoke",
        options: [
            CommandOption("--recipient", takesValue: true),
            CommandOption("--service", takesValue: true),
            CommandOption("--deactivate-active"),
            CommandOption("--dry-run")
        ],
        allowsPositionals: true
    )
    package static let automationForward = CommandSpec(
        command: "automation-forward",
        options: [CommandOption("--max-files", takesValue: true)],
        allowsPositionals: true
    )
    package static let broker = CommandSpec(
        command: "broker",
        options: [CommandOption("--remove-plist")],
        allowsPositionals: true
    )
    package static let reset = CommandSpec(command: "reset")
}
