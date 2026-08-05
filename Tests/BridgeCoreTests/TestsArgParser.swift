@testable import BridgeCore
import Foundation

func runArgParserTests() throws {
    try testArgParserParsesFlagAndOptionMatrixPerSubcommand()
    try testArgParserRejectsUnknownArgumentNamingArgumentAndCommand()
    try testArgParserRequiresValueForValuedOption()
    try testArgParserIntValueParsesAndRejectsNonNumeric()
    try testArgParserSmokeRecipientAndServiceOptions()
    try testArgParserConfigureSafetyValuePassthrough()
    try testArgParserConfigureCodexCwdValuePassthrough()
    try testConfigureCodexCwdPersistsAndPreservesSafety()
    try testConfigureCodexCwdRejectsInvalidPathsWithoutSaving()
    try testDoctorReportsCodexCwdValidity()
    try testArgParserCollectsPositionalsInOrder()
    try testArgParserRejectsUnexpectedPositional()
    try testArgParserKeepsFirstOccurrenceOfDuplicateOption()
}

private func argParserFailureMessage(_ args: [String], _ spec: CommandSpec) -> String? {
    do {
        _ = try parseCommandArgs(args, spec: spec)
        return nil
    } catch {
        return String(describing: error)
    }
}

func testArgParserParsesFlagAndOptionMatrixPerSubcommand() throws {
    let install = try parseCommandArgs(["--probe-computer-use"], spec: CodexMsgCtlSpec.install)
    try expect(install.has("--probe-computer-use"), "install parses --probe-computer-use flag")
    try expect(install.options.isEmpty && install.positionals.isEmpty, "install matrix has no options or positionals")

    let start = try parseCommandArgs([], spec: CodexMsgCtlSpec.start)
    try expect(start.flags.isEmpty && start.options.isEmpty && start.positionals.isEmpty, "start parses empty argument list")

    let stop = try parseCommandArgs(["--remove-plist"], spec: CodexMsgCtlSpec.stop)
    try expect(stop.has("--remove-plist"), "stop parses --remove-plist flag")

    let repair = try parseCommandArgs(["--dry-run", "--max-replay", "10", "--no-replay"], spec: CodexMsgCtlSpec.repair)
    try expect(repair.has("--dry-run"), "repair parses --dry-run flag")
    try expect(repair.has("--no-replay"), "repair parses --no-replay flag")
    try expect(repair.value("--max-replay") == "10", "repair parses --max-replay value")

    let doctor = try parseCommandArgs(["--probe-computer-use"], spec: CodexMsgCtlSpec.doctor)
    try expect(doctor.has("--probe-computer-use"), "doctor parses --probe-computer-use flag")

    let gates = try parseCommandArgs(["--strict", "--service", "SMS"], spec: CodexMsgCtlSpec.gates)
    try expect(gates.has("--strict"), "gates parses --strict flag")
    try expect(gates.value("--service") == "SMS", "gates parses --service value")

    let trustedGates = try parseCommandArgs(
        ["--runbook", "--recipient", "+15551230000", "--service", "SMS"],
        spec: CodexMsgCtlSpec.trustedGates
    )
    try expect(trustedGates.has("--runbook"), "trusted-gates parses --runbook flag")
    try expect(trustedGates.value("--recipient") == "+15551230000", "trusted-gates parses --recipient value")
    try expect(trustedGates.value("--service") == "SMS", "trusted-gates parses --service value")

    let configure = try parseCommandArgs(["--preserve-safety"], spec: CodexMsgCtlSpec.configure)
    try expect(configure.has("--preserve-safety"), "configure parses --preserve-safety flag")
    let configureHelp = try parseCommandArgs(["--help"], spec: CodexMsgCtlSpec.configure)
    try expect(configureHelp.has("--help"), "configure parses --help flag")
    let configureShortHelp = try parseCommandArgs(["-h"], spec: CodexMsgCtlSpec.configure)
    try expect(configureShortHelp.has("-h"), "configure parses -h flag")

    let smokeAutomation = try parseCommandArgs(
        ["automation", "--deactivate-active", "--dry-run"],
        spec: CodexMsgCtlSpec.smoke
    )
    try expect(smokeAutomation.positionals == ["automation"], "smoke automation keeps subcommand positional")
    try expect(smokeAutomation.has("--deactivate-active"), "smoke automation parses --deactivate-active flag")
    try expect(smokeAutomation.has("--dry-run"), "smoke automation parses --dry-run flag")

    let automationForward = try parseCommandArgs(["once", "--max-files", "5"], spec: CodexMsgCtlSpec.automationForward)
    try expect(automationForward.positionals == ["once"], "automation-forward keeps once positional")
    try expect(automationForward.value("--max-files") == "5", "automation-forward parses --max-files value")

    let brokerStop = try parseCommandArgs(["stop", "--remove-plist"], spec: CodexMsgCtlSpec.broker)
    try expect(brokerStop.positionals == ["stop"], "broker keeps action positional")
    try expect(brokerStop.has("--remove-plist"), "broker parses --remove-plist flag")

    let reset = try parseCommandArgs([], spec: CodexMsgCtlSpec.reset)
    try expect(reset.flags.isEmpty && reset.options.isEmpty && reset.positionals.isEmpty, "reset parses empty argument list")

    let status = try parseCommandArgs([], spec: CodexMsgCtlSpec.status)
    try expect(status.flags.isEmpty && status.options.isEmpty && status.positionals.isEmpty, "status parses empty argument list")
}

func testArgParserRejectsUnknownArgumentNamingArgumentAndCommand() throws {
    let message = argParserFailureMessage(["--bogus"], CodexMsgCtlSpec.install)
    try expect(message != nil, "unknown flag is rejected")
    try expect(message?.contains("--bogus") == true, "unknown flag error names the offending argument")
    try expect(message?.contains("install") == true, "unknown flag error names the subcommand")

    let smokeMessage = argParserFailureMessage(["text", "--frequency", "high"], CodexMsgCtlSpec.smoke)
    try expect(smokeMessage?.contains("--frequency") == true, "unknown smoke option error names the offending argument")
    try expect(smokeMessage?.contains("smoke") == true, "unknown smoke option error names the subcommand")
}

func testArgParserRequiresValueForValuedOption() throws {
    let message = argParserFailureMessage(["--service"], CodexMsgCtlSpec.gates)
    try expect(message != nil, "valued option without value is rejected")
    try expect(message?.contains("--service") == true, "missing value error names the option")
    try expect(message?.contains("value") == true, "missing value error mentions the missing value")

    let safetyMessage = argParserFailureMessage(["--safety"], CodexMsgCtlSpec.configure)
    try expect(safetyMessage?.contains("--safety") == true, "configure --safety without value is rejected")
}

func testArgParserIntValueParsesAndRejectsNonNumeric() throws {
    let repair = try parseCommandArgs(["--max-replay", "12"], spec: CodexMsgCtlSpec.repair)
    let maxReplay = try repair.intValue("--max-replay")
    try expect(maxReplay == 12, "intValue parses numeric --max-replay")
    let absent = try repair.intValue("--max-files")
    try expect(absent == nil, "intValue returns nil for absent option")

    let nonNumeric = try parseCommandArgs(["--max-replay", "abc"], spec: CodexMsgCtlSpec.repair)
    do {
        _ = try nonNumeric.intValue("--max-replay")
        try expect(false, "intValue rejects non-numeric --max-replay")
    } catch let error as ArgParserError {
        try expect(error.description.contains("--max-replay"), "intValue error names the option")
        try expect(error.description.contains("abc"), "intValue error includes the offending value")
    }

    let maxFiles = try parseCommandArgs(["once", "--max-files", "7"], spec: CodexMsgCtlSpec.automationForward)
    let maxFilesValue = try maxFiles.intValue("--max-files")
    try expect(maxFilesValue == 7, "intValue parses numeric --max-files")
    let badMaxFiles = try parseCommandArgs(["once", "--max-files", "many"], spec: CodexMsgCtlSpec.automationForward)
    try expect((try? badMaxFiles.intValue("--max-files")) == nil, "intValue rejects non-numeric --max-files")

    let negative = try parseCommandArgs(["--max-replay", "-3"], spec: CodexMsgCtlSpec.repair)
    let negativeValue = try negative.intValue("--max-replay")
    try expect(negativeValue == -3, "intValue passes negative integers through for call-site validation")
}

func testArgParserSmokeRecipientAndServiceOptions() throws {
    let parsed = try parseCommandArgs(
        ["text", "--recipient", "+15550001111", "--service", "SMS"],
        spec: CodexMsgCtlSpec.smoke
    )
    try expect(parsed.positionals == ["text"], "smoke subcommand collected as positional")
    try expect(parsed.value("--recipient") == "+15550001111", "smoke parses --recipient value")
    try expect(parsed.value("--service") == "SMS", "smoke parses --service value")
    try expect(parsed.value("--recipient") != nil && parsed.flags.isEmpty, "smoke recipient/service parse leaves no stray flags")

    let defaulted = try parseCommandArgs(["app-server"], spec: CodexMsgCtlSpec.smoke)
    try expect(defaulted.value("--recipient") == nil, "smoke without --recipient leaves option unset for config fallback")
    try expect(defaulted.value("--service") == nil, "smoke without --service leaves option unset for default")
}

func testArgParserConfigureSafetyValuePassthrough() throws {
    for profile in ["standard", "permissive", "preserve"] {
        let parsed = try parseCommandArgs(["--safety", profile], spec: CodexMsgCtlSpec.configure)
        try expect(parsed.value("--safety") == profile, "configure passes --safety \(profile) through unchanged")
    }
    let unknownProfile = try parseCommandArgs(["--safety", "danger"], spec: CodexMsgCtlSpec.configure)
    try expect(unknownProfile.value("--safety") == "danger", "configure passes unrecognized --safety value through for call-site validation")
}

func testArgParserConfigureCodexCwdValuePassthrough() throws {
    let parsed = try parseCommandArgs(
        ["--codex-cwd", "/Users/moss/Developer/Moss", "--preserve-safety"],
        spec: CodexMsgCtlSpec.configure
    )
    try expect(parsed.value("--codex-cwd") == "/Users/moss/Developer/Moss", "configure parses --codex-cwd path")
    try expect(parsed.has("--preserve-safety"), "configure combines --codex-cwd with --preserve-safety")

    let missingValue = argParserFailureMessage(["--codex-cwd"], CodexMsgCtlSpec.configure)
    try expect(missingValue?.contains("--codex-cwd") == true, "configure --codex-cwd without a value is rejected")
}

func testConfigureCodexCwdPersistsAndPreservesSafety() throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    let target = paths.projectRoot.appendingPathComponent("Moss")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

    var original = defaultBridgeConfig(paths: paths)
    applySafetyProfile(.permissive, to: &original)
    try stores.config.save(original)

    let cwdOnly = try parseCommandArgs(["--codex-cwd", target.path], spec: CodexMsgCtlSpec.configure)
    let result = try applyConfigureCommand(cwdOnly, paths: paths, stores: stores)
    let saved = try stores.config.load()
    try expect(result.safetyProfile == .preserve, "cwd-only configure defaults to preserving existing safety settings")
    try expect(saved.codex.cwd == target.path, "configure saves the requested Codex cwd")
    try expect(saved.effectiveOutgoingAttachmentMode == original.effectiveOutgoingAttachmentMode, "cwd-only configure preserves outgoing attachment mode")
    try expect(saved.effectiveOutgoingAttachmentRoots == original.effectiveOutgoingAttachmentRoots, "cwd-only configure preserves outgoing attachment roots")
    try expect(saved.effectivePermissionBroker == original.effectivePermissionBroker, "cwd-only configure preserves permission broker settings")

    let approved = try parseCommandArgs(
        ["--codex-cwd", target.path, "--preserve-safety"],
        spec: CodexMsgCtlSpec.configure
    )
    let approvedResult = try applyConfigureCommand(approved, paths: paths, stores: stores)
    try expect(approvedResult.safetyProfile == .preserve, "approved deployment command honors --preserve-safety")
    try expect(approvedResult.config.codex.cwd == target.path, "approved deployment command keeps the requested cwd")
}

func testConfigureCodexCwdRejectsInvalidPathsWithoutSaving() throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var original = defaultBridgeConfig(paths: paths)
    applySafetyProfile(.permissive, to: &original)
    try stores.config.save(original)

    let regularFile = paths.tmpDir.appendingPathComponent("not-a-directory")
    try Data("file".utf8).write(to: regularFile)
    let cases = [
        ("relative/path", "absolute"),
        (paths.projectRoot.appendingPathComponent("missing").path, "does not exist"),
        (regularFile.path, "not a directory")
    ]
    for (candidate, expectedDetail) in cases {
        let parsed = try parseCommandArgs(["--codex-cwd", candidate], spec: CodexMsgCtlSpec.configure)
        do {
            _ = try applyConfigureCommand(parsed, paths: paths, stores: stores)
            try expect(false, "invalid Codex cwd should be rejected: \(candidate)")
        } catch let error as StoreError {
            try expect(error.description.contains(expectedDetail), "invalid cwd error explains \(expectedDetail)")
        }
        let unchanged = try stores.config.load()
        try expect(unchanged == original, "invalid cwd does not save or otherwise mutate config")
    }
}

func testDoctorReportsCodexCwdValidity() throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let directory = paths.projectRoot.appendingPathComponent("Moss")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = paths.tmpDir.appendingPathComponent("not-a-cwd")
    try Data("file".utf8).write(to: file)

    let valid = codexCwdDoctorCheck(directory.path)
    try expect(valid.ok && valid.detail == directory.path, "Doctor accepts and reports an existing absolute Codex cwd")
    try expect(!codexCwdDoctorCheck("relative/path").ok, "Doctor rejects a relative Codex cwd")
    try expect(!codexCwdDoctorCheck(paths.projectRoot.appendingPathComponent("missing").path).ok, "Doctor reports a missing Codex cwd")
    try expect(!codexCwdDoctorCheck(file.path).ok, "Doctor rejects a regular file as Codex cwd")
}

func testArgParserCollectsPositionalsInOrder() throws {
    let broker = try parseCommandArgs(["events", "50"], spec: CodexMsgCtlSpec.broker)
    try expect(broker.positionals == ["events", "50"], "broker positionals are collected in order")

    let mixed = try parseCommandArgs(
        ["first", "--recipient", "+15550001111", "second", "third"],
        spec: CodexMsgCtlSpec.smoke
    )
    try expect(mixed.positionals == ["first", "second", "third"], "positionals keep order across interleaved options")
}

func testArgParserRejectsUnexpectedPositional() throws {
    let message = argParserFailureMessage(["extra"], CodexMsgCtlSpec.status)
    try expect(message != nil, "positional is rejected when the spec does not allow positionals")
    try expect(message?.contains("extra") == true, "unexpected positional error names the argument")
    try expect(message?.contains("status") == true, "unexpected positional error names the subcommand")
}

func testArgParserKeepsFirstOccurrenceOfDuplicateOption() throws {
    let parsed = try parseCommandArgs(
        ["--service", "SMS", "--service", "iMessage"],
        spec: CodexMsgCtlSpec.gates
    )
    try expect(parsed.value("--service") == "SMS", "duplicate options keep the first occurrence to match legacy parsing")
}
