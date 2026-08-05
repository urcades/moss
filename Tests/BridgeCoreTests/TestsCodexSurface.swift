@testable import BridgeCore
import Foundation

/// Phase 5 codex-surface suite: the protocol drift alarm (schema fixture
/// parsing + diff, warn-once/version-rearm semantics, state merge) and the
/// Task 2 bridge-context digest / orchestration instructions.
func runCodexSurfaceTests() async throws {
    try testCodexSchemaFixtureParsesAndVerifiesFullSurface()
    try testCodexSchemaFixtureMissingMethodsAreDiffed()
    try testCodexSchemaFixtureSoftDriftIsToleratedNotAlarmed()
    try testCodexSchemaFixtureMalformedAndMissingFilesThrow()
    try testCodexSurfaceWarnsOnceAndVersionChangeReArms()
    try testCodexSurfaceGenerationFailureWarnsOnceAndUnavailableStaysSilent()
    try testCodexSurfaceTransientFailurePreservesVerifiedStateAndDoctorStaysOK()
    try testCodexSurfaceTransientFailurePreservesGenerationFailedDetail()
    try testCodexSurfaceStateMergeRoundTrip()
    try testCodexSurfaceCheckCadence()
    try testCodexSurfaceCheckTransientRetryCadence()
    try testOrchestrationInstructionsReferenceOnlyDurableSurfaces()
    try testBridgeContextDigestRendersFromSeededState()
    try await testPromptAssemblyIncludesDigestExactlyOnce()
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
    let diff = missingConsumedMethods(in: surface)
    try expect(diff.hard.isEmpty && diff.soft.isEmpty, "the full surface diff reports nothing missing")
    try expect(CodexConsumedSurface.hardMethodCount == 15, "the frozen HARD surface stays at its audited size (update deliberately with CodexAppServerSupport)")
    try expect(CodexConsumedSurface.softMethodCount == 13, "the frozen SOFT surface stays at its audited size (update deliberately with CodexAppServerSupport)")
    try expect(CodexConsumedSurface.requiredMethodCount == 28, "hard + soft still cover the full audited consumed surface")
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
    let diff = missingConsumedMethods(in: try parseCodexSchemaSurface(directory: dir))
    try expect(diff.hard == ["thread/resume", "turn/completed", "turn/start"], "the hard diff lists exactly the doctored-out hard methods, sorted")
    try expect(diff.soft.isEmpty, "hard-only drift leaves the soft diff empty")
}

/// Dropping only SOFT methods (optional inventory calls, deltas) is
/// tolerated drift: the check verifies, never texts, and Doctor stays OK
/// with a "tolerated drift" note.
func testCodexSchemaFixtureSoftDriftIsToleratedNotAlarmed() throws {
    let dir = codexSurfaceFixtureDir()
    defer { try? FileManager.default.removeItem(at: dir) }
    try writeCodexSchemaFixture(
        dir: dir,
        clientMethods: CodexConsumedSurface.clientRequestMethods.filter { $0 != "skills/list" && $0 != "thread/name/set" },
        serverRequestMethods: CodexConsumedSurface.serverRequestMethods.filter { $0 != "execCommandApproval" },
        notificationMethods: CodexConsumedSurface.serverNotificationMethods.filter { $0 != "item/agentMessage/delta" }
    )
    let diff = missingConsumedMethods(in: try parseCodexSchemaSurface(directory: dir))
    try expect(diff.hard.isEmpty, "soft-only drift leaves the hard diff empty")
    try expect(diff.soft == ["execCommandApproval", "item/agentMessage/delta", "skills/list", "thread/name/set"], "the soft diff lists the tolerated methods, sorted")

    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let decision = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .verified(toleratedMissing: diff.soft, version: "codex-cli 0.145.0"),
        now: now
    )
    try expect(decision.warningText == nil, "tolerated drift never texts")
    try expect(decision.state.missingMethods == nil, "tolerated drift is not a missing episode")
    try expect(decision.state.toleratedMissingMethods == diff.soft, "tolerated drift persists for Doctor")
    try expect(decision.state.lastVerifiedAt == DateCodec.iso(now), "soft-only drift still counts as verified")
    let rows = codexSurfaceDoctorChecks(decision.state)
    try expect(rows.first?.ok == true, "tolerated drift keeps the Doctor section OK")
    try expect(rows.first?.detail.contains("tolerated drift: execCommandApproval, item/agentMessage/delta, skills/list, thread/name/set") == true, "the Doctor note lists the tolerated methods")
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
        outcome: .missing(methods: ["turn/start"], toleratedMissing: [], version: "codex-cli 0.143.0"),
        now: now
    )
    try expect(
        first.warningText == "⚠️ Codex codex-cli 0.143.0 no longer exposes: turn/start. The bridge may misbehave — check for a bridge update.",
        "the first missing episode produces the exact warning text"
    )
    try expect(first.state.missingMethods == ["turn/start"], "the missing set persists")

    let repeat1 = codexSurfaceCheckDecision(
        previous: first.state,
        outcome: .missing(methods: ["turn/start"], toleratedMissing: [], version: "codex-cli 0.143.0"),
        now: now.addingTimeInterval(86_400)
    )
    try expect(repeat1.warningText == nil, "the same missing set and version does not re-warn")

    let versionBump = codexSurfaceCheckDecision(
        previous: repeat1.state,
        outcome: .missing(methods: ["turn/start"], toleratedMissing: [], version: "codex-cli 0.144.0"),
        now: now.addingTimeInterval(2 * 86_400)
    )
    try expect(versionBump.warningText != nil, "a codex version change re-arms the warning")

    let changedSet = codexSurfaceCheckDecision(
        previous: versionBump.state,
        outcome: .missing(methods: ["thread/resume", "turn/start"], toleratedMissing: [], version: "codex-cli 0.144.0"),
        now: now.addingTimeInterval(3 * 86_400)
    )
    try expect(changedSet.warningText?.contains("thread/resume, turn/start") == true, "a changed missing set re-warns with the new list")

    let recovered = codexSurfaceCheckDecision(
        previous: changedSet.state,
        outcome: .verified(toleratedMissing: [], version: "codex-cli 0.144.1"),
        now: now.addingTimeInterval(4 * 86_400)
    )
    try expect(recovered.warningText == nil && recovered.state.missingMethods == nil, "a verified pass is silent and clears the missing set")
    try expect(recovered.state.lastVerifiedAt == DateCodec.iso(now.addingTimeInterval(4 * 86_400)), "verification stamps lastVerifiedAt")
    try expect(recovered.state.lastWarnedSignature == nil, "verification clears the warn signature")

    let regressed = codexSurfaceCheckDecision(
        previous: recovered.state,
        outcome: .missing(methods: ["turn/start"], toleratedMissing: [], version: "codex-cli 0.144.0"),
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
    let verified = codexSurfaceCheckDecision(previous: nil, outcome: .verified(toleratedMissing: [], version: "codex-cli 0.142.5"), now: now)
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

/// A transient failure landing on an open generation-failed episode must
/// not relabel it: the Doctor FAIL row keys off the stored
/// generation-failed signature, so its detail is preserved.
func testCodexSurfaceTransientFailurePreservesGenerationFailedDetail() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let failed = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .generationFailed(detail: "schema emitter crashed", version: "codex-cli 0.150.0"),
        now: now
    )
    let transient = codexSurfaceCheckDecision(
        previous: failed.state,
        outcome: .transientFailure(detail: "codex timed out after 30000ms"),
        now: now.addingTimeInterval(3_600)
    )
    try expect(transient.state.lastFailureDetail == "schema emitter crashed", "the generation-failed episode's detail survives a transient blip")
    try expect(transient.state.lastWarnedSignature == failed.state.lastWarnedSignature, "the episode signature is untouched")
    let rows = codexSurfaceDoctorChecks(transient.state)
    try expect(rows.first?.ok == false, "the FAIL row persists across the transient blip")
    try expect(rows.first?.detail.contains("schema emitter crashed") == true, "the FAIL row still shows the episode's own detail")

    // Without an open generation-failed episode, the transient detail is
    // recorded as usual.
    let plainTransient = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .transientFailure(detail: "spawn failed"),
        now: now
    )
    try expect(plainTransient.state.lastFailureDetail == "spawn failed", "a plain transient failure records its own detail")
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

// MARK: - Task 2: orchestration instructions + bridge-context digest

/// The orchestration section teaches only durable surfaces: shell + the
/// codex CLI and file-based automations — never the desktop-only
/// codex_app.* agent tools.
func testOrchestrationInstructionsReferenceOnlyDurableSurfaces() throws {
    let instructions = BridgeConstants.baseBridgeInstructions
    try expect(instructions.contains("codex exec"), "instructions teach codex exec for separate-session work")
    try expect(instructions.contains("~/.codex/automations/<id>/automation.toml"), "instructions teach file-based automation creation")
    try expect(instructions.contains("relays completed automation runs back to this chat"), "instructions promise the bridge relay loop")
    try expect(instructions.contains("Never assume `codex_app.*` tools exist here"), "instructions warn off the desktop-only agent tools")
    try expect(instructions.contains("prefer one scheduled automation over busy-waiting"), "instructions steer long multitask work to automations")
}

/// The digest renders from seeded state: nil when empty, the primary line
/// for a single thread, and capped sections when many threads/routes exist.
func testBridgeContextDigestRendersFromSeededState() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let staleAfterMs = 36 * 60 * 60 * 1_000
    var state = automationDeliveryState(routes: [])
    try expect(bridgeContextDigest(state: state, staleAfterMs: staleAfterMs, now: now) == nil, "an empty state renders no digest")

    state.threads = [BridgeThread(
        key: "todo-list",
        displayName: "todo-list",
        recipient: "+1",
        service: "iMessage",
        status: ThreadStatus.idle.rawValue,
        summary: "Keep my TODO list updated",
        createdAt: "2026-07-05T09:00:00.000Z",
        lastActivityAt: "2026-07-05T11:00:00.000Z"
    )]
    let single = bridgeContextDigest(state: state, staleAfterMs: staleAfterMs, now: now)
    try expect(single == "Bridge context: primary thread todo-list (Keep my TODO list updated).", "a single live thread renders the primary line")

    // Many threads (one pinned automation thread excluded from primary),
    // plus routes: sections cap and the whole digest stays within 6 lines.
    for index in 1...6 {
        state.upsertThread(BridgeThread(
            key: "task-\(index)",
            displayName: "task-\(index)",
            recipient: "+1",
            service: "iMessage",
            summary: String(repeating: "long summary \(index) ", count: 20),
            createdAt: "2026-07-05T0\(index):00:00.000Z",
            lastActivityAt: "2026-07-05T10:0\(index):00.000Z"
        ))
    }
    state.upsertThread(BridgeThread(
        key: "morning-digest",
        displayName: "morning-digest",
        recipient: "+1",
        service: "iMessage",
        createdAt: "2026-07-01T00:00:00.000Z",
        lastActivityAt: "2026-07-05T11:59:00.000Z",
        pinned: true
    ))
    var healthy = automationChannelRoute(automationId: "morning-digest", name: "Morning Digest")
    healthy.lastDeliveredAt = "2026-07-05T11:00:00.000Z"
    var stale = automationChannelRoute(automationId: "old-report", name: "Old Report")
    stale.lastDeliveredAt = "2026-07-01T00:00:00.000Z"
    state.automationRoutes = [healthy, stale] + (1...5).map { automationChannelRoute(automationId: "extra-\($0)", name: "Extra \($0)") }
    let many = bridgeContextDigest(state: state, staleAfterMs: staleAfterMs, now: now)!
    let lines = many.components(separatedBy: "\n")
    try expect(lines.count <= 6, "the digest is capped at 6 lines (got \(lines.count))")
    try expect(lines[0] == "Bridge context: primary thread todo-list (Keep my TODO list updated).", "the pinned automation thread is never the primary")
    try expect(lines[1].hasPrefix("Other live threads: "), "other live threads render on one line")
    try expect(!lines[1].contains("morning-digest") || lines[1].contains("task-"), "other threads are listed by recency")
    try expect(lines[1].components(separatedBy: ";").count <= 4, "other threads cap at 4")
    let routesLine = lines.first { $0.hasPrefix("Automation routes: ") }
    try expect(routesLine?.contains("Morning Digest (healthy)") == true, "a fresh route reads healthy")
    try expect(routesLine?.contains("Old Report (stale)") == true, "a stale route reads stale")
    try expect(routesLine?.contains("+2 more") == true, "routes past the cap collapse into a +N tail")
    for line in lines where line.contains("(") && line.hasPrefix("Other live threads") {
        try expect(line.count < 4 * 120, "summaries are truncated, keeping the digest bounded")
    }
}

/// Through the bridge, a prompt reaches the backend with the digest
/// prepended exactly once, above the user's text.
func testPromptAssemblyIncludesDigestExactlyOnce() async throws {
    let paths = automationDeliveryTestPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = automationDeliveryState(routes: [automationChannelRoute(automationId: "morning-digest", name: "Morning Digest", recipient: "+15206099095")])
    seeded.automationRoutes?[0].lastDeliveredAt = "2026-07-05T11:00:00.000Z"
    seeded.threads = []
    try stores.state.save(seeded)
    let message = MessageItem(
        rowId: 1, guid: "digest-once-1", text: "update my TODO thread with milk",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-05T11:59:00.000Z", attachments: []
    )
    let backend = AutomationChannelRecordingBackend(response: "Done.", sessionIdToReturn: "sess-digest-once")
    let fixedNow = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AutomationChannelStagedSource(stages: [[message]]) },
        makeReplySink: { _ in AutomationChannelSequencedSink(guidPrefix: "digest-once-sent") },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    _ = try await waitForAutomationChannelState(stores) { state in
        state.threads?.contains { $0.codexThreadId == "sess-digest-once" } == true
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "one codex job runs")
    let prompt = invocations[0].promptText
    try expect(prompt.hasPrefix("Bridge context: primary thread "), "the digest leads the prompt")
    try expect(prompt.components(separatedBy: "Bridge context:").count == 2, "the digest appears exactly once")
    try expect(prompt.contains("Automation routes: Morning Digest (healthy)."), "the digest includes automation route health")
    try expect(prompt.contains("update my TODO thread with milk"), "the user's text follows the digest")
    try expect(prompt.range(of: "Bridge context:")!.lowerBound < prompt.range(of: "update my TODO thread")!.lowerBound, "the digest precedes the user text")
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

/// A transient failure does not consume the 24h cadence: the next tick
/// within the ~1h retry window re-attempts, while a verified check still
/// waits the full day.
func testCodexSurfaceCheckTransientRetryCadence() throws {
    let now = DateCodec.parse("2026-07-05T12:00:00.000Z")!
    let transient = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .transientFailure(detail: "codex timed out after 30000ms"),
        now: now.addingTimeInterval(-2 * 3_600)
    )
    try expect(codexSurfaceCheckIsDue(state: transient.state, now: now), "a transient failure two hours ago is due again (short retry window)")
    let freshTransient = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .transientFailure(detail: "spawn failed"),
        now: now.addingTimeInterval(-1_800)
    )
    try expect(!codexSurfaceCheckIsDue(state: freshTransient.state, now: now), "a transient failure 30 minutes ago waits out the retry window")
    let verified = codexSurfaceCheckDecision(
        previous: nil,
        outcome: .verified(toleratedMissing: [], version: "codex-cli 0.142.5"),
        now: now.addingTimeInterval(-2 * 3_600)
    )
    try expect(!codexSurfaceCheckIsDue(state: verified.state, now: now), "a verified check two hours ago still waits the full 24h")
}
