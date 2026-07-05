import BridgeCore
import Foundation

/// Phase 5 codex-surface suite: the protocol drift alarm (schema fixture
/// parsing + diff, warn-once/version-rearm semantics, state merge) and the
/// Task 2 bridge-context digest / orchestration instructions.
func runCodexSurfaceTests() async throws {
    try testCodexSchemaFixtureParsesAndVerifiesFullSurface()
    try testCodexSchemaFixtureMissingMethodsAreDiffed()
    try testCodexSchemaFixtureMalformedAndMissingFilesThrow()
    try testCodexSurfaceWarnsOnceAndVersionChangeReArms()
    try testCodexSurfaceGenerationFailureWarnsOnceAndUnavailableStaysSilent()
    try testCodexSurfaceTransientFailurePreservesVerifiedStateAndDoctorStaysOK()
    try testCodexSurfaceStateMergeRoundTrip()
    try testCodexSurfaceCheckCadence()
}

// MARK: - Fixtures

private func codexSurfaceFixtureDir() -> URL {
    URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent("codex-surface-\(UUID().uuidString)")
}

/// Writes a small handwritten schema fixture in the real generator's shape:
/// one oneOf variant per method with properties.method as a one-element
/// enum (plus one const-shaped variant to cover both spellings).
private func writeCodexSchemaFixture(
    dir: URL,
    clientMethods: [String],
    serverRequestMethods: [String],
    notificationMethods: [String]
) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    func schemaJSON(_ methods: [String]) -> String {
        var variants: [String] = []
        for (index, method) in methods.enumerated() {
            if index == 0 {
                variants.append(#"{"type":"object","properties":{"method":{"type":"string","const":"\#(method)"}}}"#)
            } else {
                variants.append(#"{"type":"object","properties":{"method":{"type":"string","enum":["\#(method)"]}}}"#)
            }
        }
        return #"{"$schema":"http://json-schema.org/draft-07/schema#","oneOf":[\#(variants.joined(separator: ","))]}"#
    }
    try Data(schemaJSON(clientMethods).utf8).write(to: dir.appendingPathComponent("ClientRequest.json"), options: .atomic)
    try Data(schemaJSON(serverRequestMethods).utf8).write(to: dir.appendingPathComponent("ServerRequest.json"), options: .atomic)
    try Data(schemaJSON(notificationMethods).utf8).write(to: dir.appendingPathComponent("ServerNotification.json"), options: .atomic)
}

// MARK: - Parser + diff

/// A fixture advertising the full frozen surface (plus extras, as the real
/// schema does) verifies with an empty missing list.
func testCodexSchemaFixtureParsesAndVerifiesFullSurface() throws {
    let dir = codexSurfaceFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeCodexSchemaFixture(
        dir: dir,
        clientMethods: CodexConsumedSurface.clientRequestMethods + ["thread/fork", "turn/steer"],
        serverRequestMethods: CodexConsumedSurface.serverRequestMethods,
        notificationMethods: CodexConsumedSurface.serverNotificationMethods + ["thread/tokenUsage/updated"]
    )
    let surface = try parseCodexSchemaSurface(directory: dir)
    try expect(surface.clientRequestMethods.contains("initialize"), "const-shaped method variants parse")
    try expect(surface.clientRequestMethods.contains("turn/start"), "enum-shaped method variants parse")
    try expect(missingConsumedMethods(in: surface).isEmpty, "the full surface diff reports nothing missing")
    try expect(CodexConsumedSurface.requiredMethodCount == 28, "the frozen consumed surface stays at its audited size (update deliberately with CodexAppServerSupport)")
}

/// Methods dropped from any of the three files show up in the sorted diff.
func testCodexSchemaFixtureMissingMethodsAreDiffed() throws {
    let dir = codexSurfaceFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeCodexSchemaFixture(
        dir: dir,
        clientMethods: CodexConsumedSurface.clientRequestMethods.filter { $0 != "turn/start" && $0 != "thread/resume" },
        serverRequestMethods: CodexConsumedSurface.serverRequestMethods,
        notificationMethods: CodexConsumedSurface.serverNotificationMethods.filter { $0 != "turn/completed" }
    )
    let missing = missingConsumedMethods(in: try parseCodexSchemaSurface(directory: dir))
    try expect(missing == ["thread/resume", "turn/completed", "turn/start"], "the diff lists exactly the doctored-out methods, sorted")
}

/// Missing files and malformed JSON throw distinct parse errors.
func testCodexSchemaFixtureMalformedAndMissingFilesThrow() throws {
    let dir = codexSurfaceFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeCodexSchemaFixture(
        dir: dir,
        clientMethods: CodexConsumedSurface.clientRequestMethods,
        serverRequestMethods: CodexConsumedSurface.serverRequestMethods,
        notificationMethods: CodexConsumedSurface.serverNotificationMethods
    )
    try Data("not json {".utf8).write(to: dir.appendingPathComponent("ServerNotification.json"), options: .atomic)
    do {
        _ = try parseCodexSchemaSurface(directory: dir)
        throw TestFailure(description: "malformed schema file should throw")
    } catch let error as CodexSchemaParseError {
        try expect(error == .malformed("ServerNotification.json"), "malformed JSON is reported per-file")
    }
    try FileManager.default.removeItem(at: dir.appendingPathComponent("ClientRequest.json"))
    do {
        _ = try parseCodexSchemaSurface(directory: dir)
        throw TestFailure(description: "missing schema file should throw")
    } catch let error as CodexSchemaParseError {
        try expect(error == .missingFile("ClientRequest.json"), "a missing file is reported as missing, not malformed")
    }
}

// MARK: - Warn-once semantics

/// One warning per (missing set, version) episode; an unchanged outcome is
/// silent, a version change re-arms, and a verified pass clears the
/// signature so a later regression warns again.
func testCodexSurfaceWarnsOnceAndVersionChangeReArms() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let first = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .missing(methods: ["turn/start"], version: "codex-cli 0.143.0"),
        now: now
    )
    try expect(
        first.warningText == "⚠️ Codex codex-cli 0.143.0 no longer exposes: turn/start. The bridge may misbehave — check for a bridge update.",
        "the first missing episode produces the exact warning text"
    )
    try expect(first.state.missingMethods == ["turn/start"], "the missing set persists")

    let repeat1 = codexSurfaceCheckDecision(
        previous: first.state,
        outcome: .missing(methods: ["turn/start"], version: "codex-cli 0.143.0"),
        now: now.addingTimeInterval(86_400)
    )
    try expect(repeat1.warningText == nil, "the same missing set and version does not re-warn")

    let versionBump = codexSurfaceCheckDecision(
        previous: repeat1.state,
        outcome: .missing(methods: ["turn/start"], version: "codex-cli 0.144.0"),
        now: now.addingTimeInterval(2 * 86_400)
    )
    try expect(versionBump.warningText != nil, "a codex version change re-arms the warning")

    let changedSet = codexSurfaceCheckDecision(
        previous: versionBump.state,
        outcome: .missing(methods: ["thread/resume", "turn/start"], version: "codex-cli 0.144.0"),
        now: now.addingTimeInterval(3 * 86_400)
    )
    try expect(changedSet.warningText?.contains("thread/resume, turn/start") == true, "a changed missing set re-warns with the new list")

    let recovered = codexSurfaceCheckDecision(
        previous: changedSet.state,
        outcome: .verified(version: "codex-cli 0.144.1"),
        now: now.addingTimeInterval(4 * 86_400)
    )
    try expect(recovered.warningText == nil && recovered.state.missingMethods == nil, "a verified pass is silent and clears the missing set")
    try expect(recovered.state.lastVerifiedAt == DateCodec.iso(now.addingTimeInterval(4 * 86_400)), "verification stamps lastVerifiedAt")
    try expect(recovered.state.lastWarnedSignature == nil, "verification clears the warn signature")

    let regressed = codexSurfaceCheckDecision(
        previous: recovered.state,
        outcome: .missing(methods: ["turn/start"], version: "codex-cli 0.144.0"),
        now: now.addingTimeInterval(5 * 86_400)
    )
    try expect(regressed.warningText != nil, "a regression after a verified pass warns again")
}

/// Generation failing in a new way warns once per version; a codex too old
/// to generate schemas stays silent (Doctor note only).
func testCodexSurfaceGenerationFailureWarnsOnceAndUnavailableStaysSilent() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let failed = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .generationFailed(detail: "schema emitter crashed", version: "codex-cli 0.150.0"),
        now: now
    )
    try expect(failed.warningText?.contains("schema generation failed in a new way") == true, "a new-kind generation failure warns")
    let failedAgain = codexSurfaceCheckDecision(
        previous: failed.state,
        outcome: .generationFailed(detail: "schema emitter crashed", version: "codex-cli 0.150.0"),
        now: now.addingTimeInterval(86_400)
    )
    try expect(failedAgain.warningText == nil, "the same generation failure does not re-warn")
    let doctorRows = codexSurfaceDoctorChecks(failedAgain.state)
    try expect(doctorRows.first?.ok == false, "a generation failure is a Doctor FAIL row")

    let unavailable = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .generatorUnavailable(detail: "generate-json-schema subcommand absent (older codex)", version: "codex-cli 0.120.0"),
        now: now
    )
    try expect(unavailable.warningText == nil, "an older codex without the generator never texts")
    let unavailableRows = codexSurfaceDoctorChecks(unavailable.state)
    try expect(unavailableRows.first?.ok == true, "generator unavailability is an OK Doctor note")
    try expect(unavailableRows.first?.detail.contains("schema generation unavailable") == true, "the Doctor note explains the inactive check")
    try expect(codexSurfaceGeneratorLooksAbsent("error: unrecognized subcommand 'generate-json-schema'"), "clap-style subcommand rejection classifies as absent")
    try expect(!codexSurfaceGeneratorLooksAbsent("thread 'main' panicked at schema.rs"), "an unrelated crash does not classify as absent")
}

/// Transient failures (spawn/timeout) keep the previous verified fields,
/// never warn, and leave the Doctor row OK.
func testCodexSurfaceTransientFailurePreservesVerifiedStateAndDoctorStaysOK() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let verified = codexSurfaceCheckDecision(previous: nil, outcome: .verified(version: "codex-cli 0.142.5"), now: now)
    let transient = codexSurfaceCheckDecision(
        previous: verified.state,
        outcome: .transientFailure(detail: "codex timed out after 30000ms"),
        now: now.addingTimeInterval(86_400)
    )
    try expect(transient.warningText == nil, "a transient failure never texts")
    try expect(transient.state.lastVerifiedAt == verified.state.lastVerifiedAt, "the last verification survives a transient failure")
    try expect(transient.state.codexVersion == "codex-cli 0.142.5", "the known codex version survives a transient failure")
    let rows = codexSurfaceDoctorChecks(transient.state)
    try expect(rows.first?.ok == true, "a transient failure keeps the Doctor row OK")
    try expect(rows.first?.detail.contains("required methods \(CodexConsumedSurface.requiredMethodCount)") == true, "the Doctor row reports the required-method count")
}

// MARK: - State merge round-trip

/// The forward-biased merge keeps the newest check and never regresses
/// lastVerifiedAt or loses an open episode's warn signature to a stale save.
func testCodexSurfaceStateMergeRoundTrip() throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var seeded = automationDeliveryState(routes: [])
    seeded.codexSurfaceCheck = CodexSurfaceCheckState(
        lastCheckedAt: "2026-07-05T12:00:00.000Z",
        lastVerifiedAt: "2026-07-04T12:00:00.000Z",
        codexVersion: "codex-cli 0.142.5",
        missingMethods: ["turn/start"],
        lastWarnedSignature: "missing|turn/start|codex-cli 0.142.5"
    )
    try stores.state.save(seeded)

    // A stale writer that never saw the warning saves an older check.
    var stale = seeded
    stale.codexSurfaceCheck = CodexSurfaceCheckState(
        lastCheckedAt: "2026-07-03T12:00:00.000Z",
        lastVerifiedAt: "2026-07-03T12:00:00.000Z",
        codexVersion: "codex-cli 0.142.0"
    )
    try stores.state.save(stale)
    let afterStale = try stores.state.load().codexSurfaceCheck
    try expect(afterStale?.lastCheckedAt == "2026-07-05T12:00:00.000Z", "the newest lastCheckedAt wins the merge")
    try expect(afterStale?.missingMethods == ["turn/start"], "the open episode's missing set survives a stale save")
    try expect(afterStale?.lastWarnedSignature == "missing|turn/start|codex-cli 0.142.5", "the warn signature survives so the alarm cannot double-warn")

    // A newer verified check wins and clears the episode.
    var newer = seeded
    newer.codexSurfaceCheck = CodexSurfaceCheckState(
        lastCheckedAt: "2026-07-06T12:00:00.000Z",
        lastVerifiedAt: "2026-07-06T12:00:00.000Z",
        codexVersion: "codex-cli 0.143.0"
    )
    try stores.state.save(newer)
    let afterNewer = try stores.state.load().codexSurfaceCheck
    try expect(afterNewer?.missingMethods == nil, "a newer verified check clears the missing set")
    try expect(afterNewer?.lastVerifiedAt == "2026-07-06T12:00:00.000Z", "lastVerifiedAt moves forward with the newer check")
    try expect(afterNewer?.lastWarnedSignature == nil, "a verified merge result leaves the alarm re-armed")
}

/// The check runs on startup (nil state) and then at most once per 24h.
func testCodexSurfaceCheckCadence() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    try expect(codexSurfaceCheckIsDue(state: nil, now: now), "a never-checked state is due (helper startup)")
    let fresh = CodexSurfaceCheckState(lastCheckedAt: DateCodec.iso(now.addingTimeInterval(-3_600)))
    try expect(!codexSurfaceCheckIsDue(state: fresh, now: now), "a check an hour ago is not yet due")
    let stale = CodexSurfaceCheckState(lastCheckedAt: DateCodec.iso(now.addingTimeInterval(-25 * 3_600)))
    try expect(codexSurfaceCheckIsDue(state: stale, now: now), "a check older than 24h is due again")
    let unparseable = CodexSurfaceCheckState(lastCheckedAt: "not-a-date")
    try expect(codexSurfaceCheckIsDue(state: unparseable, now: now), "an unparseable stamp fails open to re-checking")
}
