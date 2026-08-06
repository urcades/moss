import Foundation

// MARK: - Frozen consumed-surface inventory (Task 1, Phase 5)

/// The exact Codex app-server protocol surface this bridge consumes, frozen
/// as literal method strings.
///
/// This list MUST track the consumed methods in `CodexAppServerClient.swift`
/// and `CodexAppServerRequests.swift`:
/// - `clientRequestMethods` are every `rpc.request(method:)` /
///   `optionalRequest(method:)` string the bridge sends.
/// - `serverRequestMethods` are the request cases of `AppServerMethod` the
///   bridge answers mid-turn (approvals, dynamic tools, elicitation).
/// - `serverNotificationMethods` are the notification cases the turn
///   collector interprets.
/// The `bridge/serverRequest/*` names are bridge-synthesized diagnostics,
/// not protocol methods, and are deliberately excluded.
///
/// Grounded against `codex app-server generate-json-schema` output from
/// codex-cli 0.142.5 (2026-07-05): every method below is present in that
/// version's ClientRequest/ServerRequest/ServerNotification schemas.
///
/// Classification rule (hard vs soft):
/// - HARD: the bridge function breaks without it — the message loop cannot
///   start/resume/run turns, answer blocking approvals, or observe turn
///   completion. A hard method going missing is a drift alarm: one ⚠️ text
///   per episode plus a Doctor FAIL row.
/// - SOFT: consumed but tolerated — the bridge degrades gracefully without
///   it (optional inventory probes, cosmetic naming, streaming deltas the
///   collector can live without, decline-only responders). A soft method
///   going missing is "tolerated drift": a Doctor note line and an info
///   log, never a text, never a FAIL.
package enum CodexConsumedSurface {
    // MARK: Hard surface (missing = ⚠️ text + Doctor FAIL)

    package static let hardClientRequestMethods: [String] = [
        "initialize",
        "thread/start",
        "thread/resume",
        "thread/read",
        "turn/start",
        "mcpServer/tool/call"
    ]

    package static let hardServerRequestMethods: [String] = [
        "item/commandExecution/requestApproval",
        "item/fileChange/requestApproval",
        "item/tool/call"
    ]

    package static let hardServerNotificationMethods: [String] = [
        "thread/started",
        "turn/started",
        "turn/completed",
        "item/completed",
        "error",
        "thread/status/changed"
    ]

    // MARK: Soft surface (missing = Doctor note + info log only)

    package static let softClientRequestMethods: [String] = [
        "thread/name/set",
        "skills/list",
        "plugin/list",
        "app/list",
        "mcpServerStatus/list"
    ]

    package static let softServerRequestMethods: [String] = [
        "execCommandApproval",
        "applyPatchApproval",
        "item/tool/requestUserInput",
        "mcpServer/elicitation/request",
        "item/permissions/requestApproval",
        "account/chatgptAuthTokens/refresh",
        "attestation/generate"
    ]

    package static let softServerNotificationMethods: [String] = [
        "item/agentMessage/delta"
    ]

    // MARK: Combined views

    package static var clientRequestMethods: [String] {
        hardClientRequestMethods + softClientRequestMethods
    }

    package static var serverRequestMethods: [String] {
        hardServerRequestMethods + softServerRequestMethods
    }

    package static var serverNotificationMethods: [String] {
        hardServerNotificationMethods + softServerNotificationMethods
    }

    package static var hardMethodCount: Int {
        hardClientRequestMethods.count + hardServerRequestMethods.count + hardServerNotificationMethods.count
    }

    package static var softMethodCount: Int {
        softClientRequestMethods.count + softServerRequestMethods.count + softServerNotificationMethods.count
    }

    package static var requiredMethodCount: Int {
        hardMethodCount + softMethodCount
    }
}

// MARK: - Schema parsing

/// Methods advertised by one generated schema directory, split by the three
/// files whose oneOf variants carry `properties.method` const/enum values.
package struct CodexSchemaSurface: Equatable, Sendable {
    package var clientRequestMethods: Set<String>
    package var serverRequestMethods: Set<String>
    package var serverNotificationMethods: Set<String>

    package init(clientRequestMethods: Set<String>, serverRequestMethods: Set<String>, serverNotificationMethods: Set<String>) {
        self.clientRequestMethods = clientRequestMethods
        self.serverRequestMethods = serverRequestMethods
        self.serverNotificationMethods = serverNotificationMethods
    }
}

package enum CodexSchemaParseError: Error, Equatable, CustomStringConvertible {
    case missingFile(String)
    case malformed(String)

    package var description: String {
        switch self {
        case .missingFile(let name): return "Schema file \(name) was not generated."
        case .malformed(let name): return "Schema file \(name) is not valid JSON or lists no methods."
        }
    }
}

/// Extracts every method string a generated schema file advertises. Codex
/// emits each oneOf variant with `properties.method` as either a single
/// `const` or a one-element `enum`; this walks the whole document and
/// accepts both, so field reshuffles do not break extraction.
internal func codexSchemaMethods(inFileData data: Data) -> Set<String>? {
    guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
    var methods: Set<String> = []
    func walk(_ value: Any) {
        if let object = value as? [String: Any] {
            if let properties = object["properties"] as? [String: Any],
               let method = properties["method"] as? [String: Any] {
                if let constant = method["const"] as? String {
                    methods.insert(constant)
                }
                if let cases = method["enum"] as? [Any] {
                    for item in cases {
                        if let name = item as? String { methods.insert(name) }
                    }
                }
            }
            for child in object.values { walk(child) }
        } else if let array = value as? [Any] {
            for child in array { walk(child) }
        }
    }
    walk(root)
    return methods
}

/// Parses the three schema files the drift check consumes out of a
/// `generate-json-schema --out` directory.
internal func parseCodexSchemaSurface(directory: URL) throws -> CodexSchemaSurface {
    func methods(_ fileName: String) throws -> Set<String> {
        let url = directory.appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else {
            throw CodexSchemaParseError.missingFile(fileName)
        }
        guard let methods = codexSchemaMethods(inFileData: data), !methods.isEmpty else {
            throw CodexSchemaParseError.malformed(fileName)
        }
        return methods
    }
    return CodexSchemaSurface(
        clientRequestMethods: try methods("ClientRequest.json"),
        serverRequestMethods: try methods("ServerRequest.json"),
        serverNotificationMethods: try methods("ServerNotification.json")
    )
}

/// Missing consumed methods split by classification: `hard` alarms, `soft`
/// is tolerated drift (Doctor note + info log only).
package struct CodexConsumedSurfaceDiff: Equatable, Sendable {
    package var hard: [String]
    package var soft: [String]

    package init(hard: [String], soft: [String]) {
        self.hard = hard
        self.soft = soft
    }
}

/// Diffs the frozen consumed surface against an advertised schema surface.
/// Returns the sorted hard and soft missing sets separately so the alarm
/// path (⚠️ text + Doctor FAIL) fires only on breakage-level drift.
internal func missingConsumedMethods(in surface: CodexSchemaSurface) -> CodexConsumedSurfaceDiff {
    var hard: [String] = []
    hard += CodexConsumedSurface.hardClientRequestMethods.filter { !surface.clientRequestMethods.contains($0) }
    hard += CodexConsumedSurface.hardServerRequestMethods.filter { !surface.serverRequestMethods.contains($0) }
    hard += CodexConsumedSurface.hardServerNotificationMethods.filter { !surface.serverNotificationMethods.contains($0) }
    var soft: [String] = []
    soft += CodexConsumedSurface.softClientRequestMethods.filter { !surface.clientRequestMethods.contains($0) }
    soft += CodexConsumedSurface.softServerRequestMethods.filter { !surface.serverRequestMethods.contains($0) }
    soft += CodexConsumedSurface.softServerNotificationMethods.filter { !surface.serverNotificationMethods.contains($0) }
    return CodexConsumedSurfaceDiff(hard: hard.sorted(), soft: soft.sorted())
}

// MARK: - Check outcome and persisted state

package enum CodexSurfaceOutcome: Equatable, Sendable {
    /// Every HARD method is still advertised. `toleratedMissing` carries any
    /// soft methods gone from the schema — noted in Doctor, never alarmed.
    case verified(toleratedMissing: [String], version: String?)
    /// The schema generated, but HARD methods are gone — the loud case.
    case missing(methods: [String], toleratedMissing: [String], version: String?)
    /// Schema generation produced unusable output (a NEW failure mode) —
    /// also loud, once per version.
    case generationFailed(detail: String, version: String?)
    /// The codex build predates `generate-json-schema` (or produced no
    /// schema files at all): silent Doctor note, never a text.
    case generatorUnavailable(detail: String, version: String?)
    /// Spawn failure or timeout: log-only, retried on the next cadence.
    case transientFailure(detail: String)
}

/// Persisted drift-check state (`BridgeState.codexSurfaceCheck`).
/// Concurrent-save merge is forward-biased: the side with the newest
/// `lastCheckedAt` wins, and `lastVerifiedAt` never regresses.
package struct CodexSurfaceCheckState: Codable, Equatable, Sendable {
    package var lastCheckedAt: String
    package var lastVerifiedAt: String?
    package var codexVersion: String?
    /// HARD methods gone from the schema (the alarm set).
    package var missingMethods: [String]?
    /// SOFT methods gone from the schema (tolerated drift: Doctor note +
    /// info log, never a text, never a FAIL).
    package var toleratedMissingMethods: [String]?
    package var generatorUnavailable: Bool?
    package var lastFailureDetail: String?
    /// Signature of the last warning actually announced; re-warn only when
    /// the (missing set, version) signature changes.
    package var lastWarnedSignature: String?
    /// Kind of the last check outcome ("verified" | "missing" |
    /// "generation-failed" | "generator-unavailable" | "transient"); lets
    /// the cadence retry transient failures on the short interval.
    package var lastOutcomeKind: String?

    package init(
        lastCheckedAt: String,
        lastVerifiedAt: String? = nil,
        codexVersion: String? = nil,
        missingMethods: [String]? = nil,
        toleratedMissingMethods: [String]? = nil,
        generatorUnavailable: Bool? = nil,
        lastFailureDetail: String? = nil,
        lastWarnedSignature: String? = nil,
        lastOutcomeKind: String? = nil
    ) {
        self.lastCheckedAt = lastCheckedAt
        self.lastVerifiedAt = lastVerifiedAt
        self.codexVersion = codexVersion
        self.missingMethods = missingMethods
        self.toleratedMissingMethods = toleratedMissingMethods
        self.generatorUnavailable = generatorUnavailable
        self.lastFailureDetail = lastFailureDetail
        self.lastWarnedSignature = lastWarnedSignature
        self.lastOutcomeKind = lastOutcomeKind
    }
}

/// The applied result of one check: the new state to persist and, when the
/// episode is new, the single warning text for the primary recipient.
package struct CodexSurfaceCheckDecision: Equatable, Sendable {
    package var state: CodexSurfaceCheckState
    package var warningText: String?

    package init(state: CodexSurfaceCheckState, warningText: String? = nil) {
        self.state = state
        self.warningText = warningText
    }
}

internal func codexSurfaceWarningText(missingMethods: [String], version: String?) -> String {
    "⚠️ Codex \(version ?? "(unknown version)") no longer exposes: \(missingMethods.joined(separator: ", ")). The bridge may misbehave — check for a bridge update."
}

internal func codexSurfaceGenerationFailureWarningText(detail: String, version: String?) -> String {
    "⚠️ Codex \(version ?? "(unknown version)") schema generation failed in a new way (\(detail)). The bridge can no longer verify its protocol surface — check for a bridge update."
}

private func codexSurfaceWarnSignature(kind: String, methods: [String], version: String?) -> String {
    "\(kind)|\(methods.joined(separator: ","))|\(version ?? "")"
}

/// Folds one check outcome into the persisted state, deciding whether this
/// episode warrants the once-per-episode warning. Warn-once semantics: the
/// signature (outcome kind + missing set + codex version) must differ from
/// the last announced one, so an unchanged failure stays silent but a codex
/// version change (or a different missing set) re-arms the warning.
internal func codexSurfaceCheckDecision(
    previous: CodexSurfaceCheckState?,
    outcome: CodexSurfaceOutcome,
    now: Date
) -> CodexSurfaceCheckDecision {
    let stamp = DateCodec.iso(now)
    switch outcome {
    case .verified(let tolerated, let version):
        return CodexSurfaceCheckDecision(state: CodexSurfaceCheckState(
            lastCheckedAt: stamp,
            lastVerifiedAt: stamp,
            codexVersion: version ?? previous?.codexVersion,
            missingMethods: nil,
            toleratedMissingMethods: tolerated.isEmpty ? nil : tolerated,
            generatorUnavailable: nil,
            lastFailureDetail: nil,
            lastWarnedSignature: nil,
            lastOutcomeKind: "verified"
        ))
    case .missing(let methods, let tolerated, let version):
        let signature = codexSurfaceWarnSignature(kind: "missing", methods: methods, version: version)
        let shouldWarn = previous?.lastWarnedSignature != signature
        return CodexSurfaceCheckDecision(
            state: CodexSurfaceCheckState(
                lastCheckedAt: stamp,
                lastVerifiedAt: previous?.lastVerifiedAt,
                codexVersion: version ?? previous?.codexVersion,
                missingMethods: methods,
                toleratedMissingMethods: tolerated.isEmpty ? nil : tolerated,
                generatorUnavailable: nil,
                lastFailureDetail: nil,
                lastWarnedSignature: signature,
                lastOutcomeKind: "missing"
            ),
            warningText: shouldWarn ? codexSurfaceWarningText(missingMethods: methods, version: version) : nil
        )
    case .generationFailed(let detail, let version):
        let signature = codexSurfaceWarnSignature(kind: "generation-failed", methods: [], version: version)
        let shouldWarn = previous?.lastWarnedSignature != signature
        return CodexSurfaceCheckDecision(
            state: CodexSurfaceCheckState(
                lastCheckedAt: stamp,
                lastVerifiedAt: previous?.lastVerifiedAt,
                codexVersion: version ?? previous?.codexVersion,
                missingMethods: previous?.missingMethods,
                toleratedMissingMethods: previous?.toleratedMissingMethods,
                generatorUnavailable: nil,
                lastFailureDetail: detail,
                lastWarnedSignature: signature,
                lastOutcomeKind: "generation-failed"
            ),
            warningText: shouldWarn ? codexSurfaceGenerationFailureWarningText(detail: detail, version: version) : nil
        )
    case .generatorUnavailable(let detail, let version):
        return CodexSurfaceCheckDecision(state: CodexSurfaceCheckState(
            lastCheckedAt: stamp,
            lastVerifiedAt: previous?.lastVerifiedAt,
            codexVersion: version ?? previous?.codexVersion,
            missingMethods: nil,
            toleratedMissingMethods: previous?.toleratedMissingMethods,
            generatorUnavailable: true,
            lastFailureDetail: detail,
            lastWarnedSignature: previous?.lastWarnedSignature,
            lastOutcomeKind: "generator-unavailable"
        ))
    case .transientFailure(let detail):
        // While the Doctor FAIL row keys off a stored generation-failed
        // signature, keep that episode's detail: a spawn/timeout blip must
        // not relabel the FAIL row with an unrelated transient message.
        let keepEpisodeDetail = previous?.lastWarnedSignature?.hasPrefix("generation-failed|") == true
        return CodexSurfaceCheckDecision(state: CodexSurfaceCheckState(
            lastCheckedAt: stamp,
            lastVerifiedAt: previous?.lastVerifiedAt,
            codexVersion: previous?.codexVersion,
            missingMethods: previous?.missingMethods,
            toleratedMissingMethods: previous?.toleratedMissingMethods,
            generatorUnavailable: previous?.generatorUnavailable,
            lastFailureDetail: keepEpisodeDetail ? previous?.lastFailureDetail : detail,
            lastWarnedSignature: previous?.lastWarnedSignature,
            lastOutcomeKind: "transient"
        ))
    }
}

/// Cadence: run on startup, then at most once per 24h.
internal let codexSurfaceCheckIntervalMs = 24 * 60 * 60 * 1_000

/// Retry cadence after a transient failure (spawn/timeout): the check
/// re-attempts within ~1h instead of consuming the full 24h window, so one
/// flaky spawn cannot blind the drift alarm for a day. lastCheckedAt still
/// advances on transient outcomes (simpler than a sentinel stamp); the
/// short interval below is what keeps the retry prompt.
internal let codexSurfaceCheckTransientRetryIntervalMs = 60 * 60 * 1_000

internal func codexSurfaceCheckIsDue(state: CodexSurfaceCheckState?, now: Date) -> Bool {
    guard let checkedAt = DateCodec.parse(state?.lastCheckedAt) else { return true }
    let intervalMs = state?.lastOutcomeKind == "transient"
        ? codexSurfaceCheckTransientRetryIntervalMs
        : codexSurfaceCheckIntervalMs
    return now.timeIntervalSince(checkedAt) * 1_000 >= Double(intervalMs)
}

// MARK: - Live check runner

/// Runs the real `codex app-server generate-json-schema --out <tmp>` probe
/// with a bounded timeout, parses the emitted schemas, and classifies the
/// outcome. Every failure degrades to an outcome value — never a throw — so
/// callers can stay fire-and-forget.
internal func runCodexSurfaceCheck(
    codexCommand: String,
    tmpDir: URL,
    runner: ProcessRunner = ProcessRunner(),
    timeoutMs: Int = 30_000,
    metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared
) async -> CodexSurfaceOutcome {
    let version = (try? await runner.run(codexCommand, ["--version"], timeoutMs: 10_000))
        .map { $0.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        .flatMap { $0.isEmpty ? nil : $0 }
    let outDir = tmpDir.appendingPathComponent("codex-surface-\(UUID().uuidString)")
    var createdTemporaryDirectory = false
    var ownedTemporaryFiles: [(url: URL, bytes: UInt64)] = []
    defer {
        if createdTemporaryDirectory {
            if ownedTemporaryFiles.isEmpty {
                ownedTemporaryFiles = bridgeOwnedTemporaryFiles(in: outDir)
                recordBridgeOwnedTemporaryFilesCreated(ownedTemporaryFiles, metrics: metrics)
            }
            try? FileManager.default.removeItem(at: outDir)
            recordBridgeOwnedTemporaryFilesRemovedIfConfirmed(ownedTemporaryFiles, metrics: metrics)
        }
    }
    do {
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        createdTemporaryDirectory = true
        _ = try await runner.run(codexCommand, ["app-server", "generate-json-schema", "--out", outDir.path], timeoutMs: timeoutMs)
        ownedTemporaryFiles = bridgeOwnedTemporaryFiles(in: outDir)
        recordBridgeOwnedTemporaryFilesCreated(ownedTemporaryFiles, metrics: metrics)
    } catch let error as ProcessRunnerError {
        switch error {
        case .nonZero(_, let result):
            let detail = [result.stderr, result.stdout].filter { !$0.isEmpty }.joined(separator: "\n")
            if codexSurfaceGeneratorLooksAbsent(detail) {
                return .generatorUnavailable(detail: "generate-json-schema subcommand absent (older codex)", version: version)
            }
            return .generationFailed(detail: String(detail.prefix(300)), version: version)
        case .failedToStart(let message), .timedOut(let message), .unsafeToTerminate(let message):
            return .transientFailure(detail: message)
        case .blocked(let message, _):
            return .transientFailure(detail: message)
        case .outputLimitExceeded(let message, _):
            return .transientFailure(detail: message)
        }
    } catch {
        return .transientFailure(detail: String(describing: error))
    }
    do {
        let surface = try parseCodexSchemaSurface(directory: outDir)
        let diff = missingConsumedMethods(in: surface)
        return diff.hard.isEmpty
            ? .verified(toleratedMissing: diff.soft, version: version)
            : .missing(methods: diff.hard, toleratedMissing: diff.soft, version: version)
    } catch CodexSchemaParseError.missingFile(let name) {
        // Exit 0 without the expected files reads as a generator that does
        // not actually implement schema emission — silent, like older codex.
        return .generatorUnavailable(detail: "schema generation produced no \(name)", version: version)
    } catch {
        return .generationFailed(detail: String(describing: error), version: version)
    }
}

/// Older codex builds reject the subcommand with a usage error; match the
/// clap-style diagnostics without pinning one exact phrasing.
internal func codexSurfaceGeneratorLooksAbsent(_ detail: String) -> Bool {
    let lowered = detail.lowercased()
    guard lowered.contains("generate-json-schema") || lowered.contains("app-server") else { return false }
    return lowered.contains("unrecognized subcommand")
        || lowered.contains("unexpected argument")
        || lowered.contains("unknown subcommand")
        || lowered.contains("invalid subcommand")
        || lowered.contains("usage:")
}

/// Doctor rows for the "Codex surface" section, rendered from persisted
/// state only (no subprocess work at doctor time).
internal func codexSurfaceDoctorChecks(_ state: CodexSurfaceCheckState?) -> [DoctorCheck] {
    guard let state else {
        return [DoctorCheck(name: "Codex surface", ok: true, detail: "not yet checked (runs on helper startup, then daily); required methods \(CodexConsumedSurface.requiredMethodCount)")]
    }
    var parts = [
        "codex \(state.codexVersion ?? "unknown")",
        "required methods \(CodexConsumedSurface.requiredMethodCount) (\(CodexConsumedSurface.hardMethodCount) hard, \(CodexConsumedSurface.softMethodCount) soft)",
        "last verified \(state.lastVerifiedAt ?? "never")",
        "last checked \(state.lastCheckedAt)"
    ]
    if let tolerated = state.toleratedMissingMethods, !tolerated.isEmpty {
        // Soft drift: consumed-but-tolerated methods gone from the schema.
        // Note-only — never flips the section to FAIL.
        parts.append("tolerated drift: \(tolerated.joined(separator: ", "))")
    }
    if state.generatorUnavailable == true {
        parts.append("schema generation unavailable on this codex (\(state.lastFailureDetail ?? "no detail")); drift check inactive")
        return [DoctorCheck(name: "Codex surface", ok: true, detail: parts.joined(separator: "; "))]
    }
    if let missing = state.missingMethods, !missing.isEmpty {
        parts.append("MISSING: \(missing.joined(separator: ", "))")
        return [DoctorCheck(name: "Codex surface", ok: false, detail: parts.joined(separator: "; "))]
    }
    if let failure = state.lastFailureDetail {
        // Generation failures are FAIL rows (drift alarm territory);
        // transient spawn/timeout failures stay OK with a note.
        let generationFailed = state.lastWarnedSignature?.hasPrefix("generation-failed|") == true
        parts.append("last failure: \(failure)")
        return [DoctorCheck(name: "Codex surface", ok: !generationFailed, detail: parts.joined(separator: "; "))]
    }
    parts.append("missing: none")
    return [DoctorCheck(name: "Codex surface", ok: true, detail: parts.joined(separator: "; "))]
}
