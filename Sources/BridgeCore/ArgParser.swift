import Foundation

/// Minimal declarative argument parsing for the control CLI.
///
/// Deliberately small (no third-party dependencies, per project policy): boolean
/// flags, valued options passed as separate tokens ("--safety standard"),
/// ordered positionals, and unknown-argument errors that name both the
/// offending token and the subcommand. Usage/help text stays with the caller.
public struct ArgParserError: Error, CustomStringConvertible, Equatable, Sendable {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

public struct CommandOption: Sendable {
    public let name: String
    public let takesValue: Bool

    public init(_ name: String, takesValue: Bool = false) {
        self.name = name
        self.takesValue = takesValue
    }
}

public struct CommandSpec: Sendable {
    /// Subcommand name used in error messages (e.g. "smoke").
    public let command: String
    public let options: [CommandOption]
    public let allowsPositionals: Bool

    public init(command: String, options: [CommandOption] = [], allowsPositionals: Bool = false) {
        self.command = command
        self.options = options
        self.allowsPositionals = allowsPositionals
    }

    func option(named name: String) -> CommandOption? {
        options.first { $0.name == name }
    }
}

public struct ParsedArgs: Sendable {
    public let command: String
    public var flags: Set<String> = []
    public var options: [String: String] = [:]
    public var positionals: [String] = []

    public func has(_ flag: String) -> Bool {
        flags.contains(flag)
    }

    public func value(_ option: String) -> String? {
        options[option]
    }

    public func intValue(_ option: String) throws -> Int? {
        guard let raw = options[option] else { return nil }
        guard let parsed = Int(raw) else {
            throw ArgParserError("Option '\(option)' for '\(command)' expects an integer value, got '\(raw)'.")
        }
        return parsed
    }
}

public func parseCommandArgs(_ args: [String], spec: CommandSpec) throws -> ParsedArgs {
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

public struct ConfigureCommandResult: Sendable {
    public let config: BridgeConfig
    public let safetyProfile: SafetyProfile

    public init(config: BridgeConfig, safetyProfile: SafetyProfile) {
        self.config = config
        self.safetyProfile = safetyProfile
    }
}

public func configureSafetyProfile(_ parsed: ParsedArgs) throws -> SafetyProfile {
    if parsed.has("--preserve-safety") {
        return .preserve
    }
    if let value = parsed.value("--safety") {
        guard let profile = SafetyProfile(rawValue: value) else {
            throw StoreError.validation("Unknown safety profile: \(value)")
        }
        return profile
    }
    if parsed.value("--codex-cwd") != nil {
        return .preserve
    }
    return .standard
}

public func validatedCodexCwd(_ path: String, fileManager: FileManager = .default) throws -> String {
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
public func applyConfigureCommand(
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
    try validateConfig(config)
    try stores.config.save(config)
    return ConfigureCommandResult(config: config, safetyProfile: profile)
}

/// Argument specs for every codexmsgctl-swift (mossctl) subcommand.
public enum CodexMsgCtlSpec {
    public static let install = CommandSpec(
        command: "install",
        options: [CommandOption("--probe-computer-use")]
    )
    public static let start = CommandSpec(command: "start")
    public static let stop = CommandSpec(
        command: "stop",
        options: [CommandOption("--remove-plist")]
    )
    public static let repair = CommandSpec(
        command: "repair",
        options: [
            CommandOption("--dry-run"),
            CommandOption("--no-replay"),
            CommandOption("--max-replay", takesValue: true)
        ]
    )
    public static let status = CommandSpec(command: "status")
    public static let configure = CommandSpec(
        command: "configure",
        options: [
            CommandOption("--help"),
            CommandOption("-h"),
            CommandOption("--preserve-safety"),
            CommandOption("--safety", takesValue: true),
            CommandOption("--codex-cwd", takesValue: true)
        ]
    )
    public static let doctor = CommandSpec(
        command: "doctor",
        options: [CommandOption("--probe-computer-use")]
    )
    public static let gates = CommandSpec(
        command: "gates",
        options: [
            CommandOption("--strict"),
            CommandOption("--service", takesValue: true)
        ]
    )
    public static let trustedGates = CommandSpec(
        command: "trusted-gates",
        options: [
            CommandOption("--runbook"),
            CommandOption("--recipient", takesValue: true),
            CommandOption("--service", takesValue: true)
        ]
    )
    public static let smoke = CommandSpec(
        command: "smoke",
        options: [
            CommandOption("--recipient", takesValue: true),
            CommandOption("--service", takesValue: true),
            CommandOption("--deactivate-active"),
            CommandOption("--dry-run")
        ],
        allowsPositionals: true
    )
    public static let automationForward = CommandSpec(
        command: "automation-forward",
        options: [CommandOption("--max-files", takesValue: true)],
        allowsPositionals: true
    )
    public static let broker = CommandSpec(
        command: "broker",
        options: [CommandOption("--remove-plist")],
        allowsPositionals: true
    )
    public static let reset = CommandSpec(command: "reset")
}
