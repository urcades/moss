import Foundation

package struct CodexAutomationRunResult: Equatable, Sendable {
    package var automationId: String
    package var sessionId: String
    package var completedAt: String?
    package var message: String
    package var path: String

    package init(automationId: String, sessionId: String, completedAt: String?, message: String, path: String) {
        self.automationId = automationId
        self.sessionId = sessionId
        self.completedAt = completedAt
        self.message = message
        self.path = path
    }
}

package struct CodexAutomationScanOptions: Equatable, Sendable {
    package var sessionIdLowerBound: String?
    package var maximumFilesToRead: Int?
    package var candidateFiles: [URL]?
    package var capturedFileSizes: [String: UInt64]?
    package var capturedModificationStamps: [String: UInt64]?

    package init(
        sessionIdLowerBound: String? = nil,
        maximumFilesToRead: Int? = nil,
        candidateFiles: [URL]? = nil,
        capturedFileSizes: [String: UInt64]? = nil,
        capturedModificationStamps: [String: UInt64]? = nil
    ) {
        self.sessionIdLowerBound = sessionIdLowerBound
        self.maximumFilesToRead = maximumFilesToRead
        self.candidateFiles = candidateFiles
        self.capturedFileSizes = capturedFileSizes
        self.capturedModificationStamps = capturedModificationStamps
    }
}

package struct CodexAutomationScanResult: Equatable, Sendable {
    package var runs: [CodexAutomationRunResult]
    package var candidateFileCount: Int
    package var skippedFileCount: Int
    package var readFileCount: Int

    package init(runs: [CodexAutomationRunResult], candidateFileCount: Int, skippedFileCount: Int, readFileCount: Int) {
        self.runs = runs
        self.candidateFileCount = candidateFileCount
        self.skippedFileCount = skippedFileCount
        self.readFileCount = readFileCount
    }
}

package struct CodexAutomationForwardingResult: Equatable, Sendable {
    package var scan: CodexAutomationScanResult
    package var forwardedCount: Int

    package init(scan: CodexAutomationScanResult, forwardedCount: Int) {
        self.scan = scan
        self.forwardedCount = forwardedCount
    }
}

package struct CodexAutomationFileSummary: Equatable, Sendable {
    package var id: String
    package var name: String
    package var status: String
    package var path: String

    package init(id: String, name: String, status: String, path: String) {
        self.id = id
        self.name = name
        self.status = status
        self.path = path
    }
}

package struct BridgeSmokeAutomationCleanupResult: Equatable, Sendable {
    package var dryRun: Bool
    package var targets: [CodexAutomationFileSummary]
    package var changedPaths: [String]

    package init(dryRun: Bool, targets: [CodexAutomationFileSummary], changedPaths: [String]) {
        self.dryRun = dryRun
        self.targets = targets
        self.changedPaths = changedPaths
    }
}

internal func upsertCodexAutomationRoute(_ route: CodexAutomationRoute, into routes: [CodexAutomationRoute]) -> [CodexAutomationRoute] {
    var updated = routes
    if let index = updated.firstIndex(where: { $0.automationId == route.automationId }) {
        var existing = updated[index]
        existing.name = route.name
        existing.recipient = route.recipient
        existing.service = route.service
        existing.createdFromGuid = route.createdFromGuid
        existing.createdFromRowId = route.createdFromRowId
        existing.createdAt = route.createdAt
        updated[index] = existing
    } else {
        updated.append(route)
    }
    return updated.sorted { $0.automationId < $1.automationId }
}

internal func sanitizedAutomationMessage(_ text: String) -> String {
    let withoutDirectives = text
        .components(separatedBy: .newlines)
        .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("::") }
        .joined(separator: "\n")
    return withoutDirectives
        .replacingOccurrences(
            of: #"\s*<heartbeat>[\s\S]*?</heartbeat>\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        .trimmingCharacters(in: .whitespacesAndNewlines)
}

/// One deliverable automation run, resolved against its route and (when the
/// thread registry is migrated) the pinned registry thread anchoring it.
package struct CodexAutomationDelivery: Sendable {
    package var route: CodexAutomationRoute
    package var run: CodexAutomationRunResult
    /// Key of the route's pinned registry thread, or nil when the state has
    /// no thread registry yet (pre-migration) and the send stays un-anchored.
    package var threadKey: String?

    package init(route: CodexAutomationRoute, run: CodexAutomationRunResult, threadKey: String?) {
        self.route = route
        self.run = run
        self.threadKey = threadKey
    }
}

/// Applies one bridge-state mutation and returns the state that is now
/// visible to readers. The default (`stores.state.update`) is correct for
/// standalone callers such as `codexmsgctl automation-forward`; the bridge
/// helper passes its own applier so the mutation also lands in the service's
/// in-memory state box.
package typealias BridgeStateMutationApplier = ((inout BridgeState) -> Void) throws -> BridgeState

/// Forwards each newly completed automation run to its Messages route with
/// **at-most-once** delivery semantics:
///
/// 1. The delivery watermark (`lastSeenSessionId`, `lastDeliveredSessionId`,
///    `lastDeliveredAt`) is persisted to bridge state **before** the reply
///    sink is invoked. If the bridge crashes after the persist but before the
///    send completes, at most that one automation message is lost — which is
///    preferred over double-texting the recipient (the previous send-then-save
///    order re-delivered on the next poll after such a crash). The same
///    mutation ensures the route's pinned registry thread and persists the
///    route's stable `threadKey`.
/// 2. If the reply sink throws, the watermark is rolled back (best effort) and
///    persisted again so the run is retried on a later poll, then the sink
///    error is rethrown. Concurrent-save merging of automation routes is
///    forward-biased (the newest `lastDeliveredAt` wins and delivery ids never
///    revert to nil), so the rollback keeps a `lastDeliveredAt` at or after
///    the failed attempt to win the merge; a route that had never delivered
///    before gets a `<base-session-id>#send-failed` placeholder that never
///    matches a real run id and keeps the failed session inside future scan
///    bounds.
/// 3. If the pre-send watermark does not persist visibly (a concurrent save
///    merged it away), the send is skipped for this poll rather than risking
///    a delivery the state cannot record.
///
/// `sendDelivery` lets the bridge helper route the send through its recording
/// path (tagged text, sent-guid indexing with kind `.automation`); nil keeps
/// the plain `replySink.sendReply` behavior for standalone callers, whose
/// sends stay un-indexed by design.
@discardableResult
package func forwardCompletedAutomationRunsOnce(
    paths: RuntimePaths,
    stores: RuntimeStores,
    replySink: any ReplySink,
    now: Date = Date(),
    maximumFilesToRead: Int? = 25,
    metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared,
    automationScanMode: AutomationScanMode = .legacy,
    rolloutFileSystem: any AutomationRolloutFileSystem = LocalAutomationRolloutFileSystem(),
    applyStateMutation: BridgeStateMutationApplier? = nil,
    sendDelivery: ((CodexAutomationDelivery) async throws -> Void)? = nil
) async throws -> CodexAutomationForwardingResult {
    let applyMutation: BridgeStateMutationApplier = applyStateMutation ?? { mutation in
        try stores.state.update { state in mutation(&state) }
    }
    let initialState = try stores.state.load()
    let routes = initialState.automationRoutes ?? []
    let legacyScan: (AutomationRolloutSnapshot?) -> CodexAutomationScanResult = { snapshot in
        let sizes = snapshot.map { Dictionary(uniqueKeysWithValues: $0.metadata.map { ($0.key.path, $0.value.size) }) }
        let stamps = snapshot.map { Dictionary(uniqueKeysWithValues: $0.metadata.map { ($0.key.path, $0.value.modificationStamp) }) }
        return completedCodexAutomationRunScan(
            in: paths.codexSessionsDir,
            routes: routes,
            options: CodexAutomationScanOptions(
                maximumFilesToRead: maximumFilesToRead,
                candidateFiles: snapshot?.files,
                capturedFileSizes: sizes,
                capturedModificationStamps: stamps
            ),
            metrics: metrics
        )
    }
    var cursorsToPersist: [String: AutomationScanCursor]?
    var observationsToPersist: [String: AutomationRolloutObservation]?
    let scan: CodexAutomationScanResult
    switch automationScanMode {
    case .legacy:
        scan = legacyScan(nil)
    case .shadow, .cursor:
        let priorCursors = initialState.automationScanCursors ?? [:]
        let priorObservations = initialState.automationRolloutObservations ?? [:]
        let snapshot: AutomationRolloutSnapshot
        do {
            snapshot = try captureAutomationRolloutSnapshot(
                in: paths.codexSessionsDir,
                fileSystem: rolloutFileSystem
            )
        } catch {
            scan = legacyScan(nil)
            cursorsToPersist = resetAutomationComparisonEvidence(priorCursors, now: now)
            observationsToPersist = priorObservations
            break
        }
        let incremental = incrementalAutomationScan(
            snapshot: snapshot,
            routes: routes,
            cursors: priorCursors,
            observations: priorObservations,
            bootstrapCandidateSessionIds: codexAutomationExecutionSessionIds(
                sessionsDirectory: paths.codexSessionsDir
            ),
            maximumFilesToRead: maximumFilesToRead,
            now: now,
            fileSystem: rolloutFileSystem,
            metrics: metrics
        )
        let routeIds = Set(routes.map(\.automationId))
        let cursorAuthorityIds = Set(routes.compactMap { route -> String? in
            guard priorCursors[route.automationId].map({ automationCursorIsAuthorityEligible($0, now: now) }) == true,
                  incremental.authoritativeAutomationIds.contains(route.automationId) else { return nil }
            return route.automationId
        })
        let fallbackIds = routeIds.subtracting(cursorAuthorityIds)
        let snapshotStable = automationRolloutSnapshotIsStable(
            snapshot,
            in: paths.codexSessionsDir,
            fileSystem: rolloutFileSystem
        )
        let canReuseEmptyLegacyDecision = automationScanMode == .shadow
            && snapshotStable
            && incremental.scan.runs.isEmpty
            && routeIds.isSubset(of: incremental.comparableAutomationIds)
        var legacy: CodexAutomationScanResult?
        if canReuseEmptyLegacyDecision {
            // A valid cursor at the unchanged end of every routed rollout
            // proves that no new actionable completion exists. Re-reading the
            // full JSONL files would produce only already-watermarked history,
            // so the authoritative legacy decision is equivalently empty.
            legacy = CodexAutomationScanResult(
                runs: [],
                candidateFileCount: incremental.scan.candidateFileCount,
                skippedFileCount: incremental.scan.skippedFileCount,
                readFileCount: 0
            )
        } else if automationScanMode == .shadow || !fallbackIds.isEmpty {
            legacy = legacyScan(snapshot)
        }
        observationsToPersist = snapshotStable ? incremental.observations : priorObservations
        if !snapshotStable {
            // Keep the pass on the captured candidate set even after drift:
            // the fallback remains bounded and a late path cannot leak into
            // only one authority. The reset below forces the next pass to
            // re-establish comparison evidence from a fresh snapshot.
            scan = legacy ?? legacyScan(snapshot)
            cursorsToPersist = resetAutomationComparisonEvidence(incremental.cursors, now: now)
            break
        }
        if automationScanMode == .cursor && fallbackIds.isEmpty {
            scan = incremental.scan
            cursorsToPersist = incremental.cursors
        } else {
            let legacy = legacy ?? legacyScan(snapshot)
            if automationScanMode == .cursor, !cursorAuthorityIds.isEmpty {
                scan = CodexAutomationScanResult(
                    runs: (incremental.scan.runs.filter { cursorAuthorityIds.contains($0.automationId) } +
                        legacy.runs.filter { fallbackIds.contains($0.automationId) })
                        .sorted { ($0.completedAt ?? "", $0.sessionId) < ($1.completedAt ?? "", $1.sessionId) },
                    candidateFileCount: max(incremental.scan.candidateFileCount, legacy.candidateFileCount),
                    skippedFileCount: max(incremental.scan.skippedFileCount, legacy.skippedFileCount),
                    readFileCount: incremental.scan.readFileCount + legacy.readFileCount
                )
            } else {
                scan = legacy
            }
            var compared = incremental.cursors
            let legacyActions = latestActionableAutomationRuns(legacy.runs, routes: routes)
            let cursorActions = latestActionableAutomationRuns(incremental.scan.runs, routes: routes)
            for route in routes {
                let id = route.automationId
                if cursorAuthorityIds.contains(id) { continue }
                let available = incremental.comparableAutomationIds.contains(id)
                let matched = available && normalizedAutomationDecision(legacyActions[id]) == normalizedAutomationDecision(cursorActions[id])
                let base = compared[id] ?? priorCursors[id]
                if let base {
                    compared[id] = automationCursorRecordingComparison(
                        base,
                        matched: matched,
                        nonemptyCompletion: legacyActions[id] != nil || cursorActions[id] != nil,
                        now: now
                    )
                }
            }
            cursorsToPersist = compared
        }
    }
    let latestRuns = Dictionary(scan.runs.map { ($0.automationId, $0) }, uniquingKeysWith: { _, latest in latest })
    var forwardedCount = 0
    for run in latestRuns.values.sorted(by: { $0.automationId < $1.automationId }) {
        let currentState = try stores.state.load()
        guard let route = currentState.automationRoutes?.first(where: { $0.automationId == run.automationId }) else { continue }
        guard route.lastDeliveredSessionId != run.sessionId else { continue }
        // Bump deliveredAt to at least the route's prior lastDeliveredAt so the
        // forward-biased state merge cannot reject the pre-send mark (which would
        // otherwise skip this run on every poll instead of retrying it).
        let deliveredAt = [run.completedAt ?? DateCodec.iso(now), route.lastDeliveredAt ?? ""].max() ?? DateCodec.iso(now)
        let heartbeatThreadId = automationHeartbeatTargetThreadId(automationsDir: paths.codexAutomationsDir, automationId: run.automationId)
        let threadStampedAt = DateCodec.iso(now)
        let persisted = try applyMutation { state in
            state.markAutomationRouteDelivered(automationId: run.automationId, sessionId: run.sessionId, deliveredAt: deliveredAt)
            state.ensureAutomationRouteThread(automationId: run.automationId, codexThreadId: heartbeatThreadId, at: threadStampedAt)
        }
        let persistedRoute = persisted.automationRoutes?.first(where: { $0.automationId == run.automationId })
        guard persistedRoute?.lastDeliveredSessionId == run.sessionId else { continue }
        let delivery = CodexAutomationDelivery(route: route, run: run, threadKey: persistedRoute?.threadKey)
        do {
            if let sendDelivery {
                try await sendDelivery(delivery)
            } else {
                _ = try await replySink.sendReply(recipient: route.recipient, service: route.service, text: run.message)
            }
        } catch let error as OutboundPostTransportPersistenceError {
            // The transport already accepted this delivery. The pre-send
            // watermark remains the at-most-once authority; rolling it back
            // here would duplicate the message after restart.
            throw error
        } catch {
            try rollBackAutomationDeliveryWatermark(applyMutation: applyMutation, priorRoute: route, failedRun: run, attemptedDeliveredAt: deliveredAt)
            throw error
        }
        forwardedCount += 1
    }

    // Cursor progress trails watermark handling and sends. A failure above
    // leaves it uncommitted, so restart replay is governed by the existing
    // delivery watermark and cannot hide an undelivered run.
    if let cursorsToPersist {
        _ = try applyMutation { state in
            state.automationScanCursors = cursorsToPersist.isEmpty ? nil : cursorsToPersist
            if let observationsToPersist {
                state.automationRolloutObservations = observationsToPersist.isEmpty ? nil : observationsToPersist
            }
        }
    } else if let observationsToPersist {
        _ = try applyMutation { state in
            state.automationRolloutObservations = observationsToPersist.isEmpty ? nil : observationsToPersist
        }
    }

    return CodexAutomationForwardingResult(scan: scan, forwardedCount: forwardedCount)
}

private func resetAutomationComparisonEvidence(
    _ cursors: [String: AutomationScanCursor],
    now: Date
) -> [String: AutomationScanCursor] {
    cursors.mapValues { automationCursorRecordingComparison($0, matched: false, nonemptyCompletion: false, now: now) }
}

private struct IncrementalAutomationScan {
    var scan: CodexAutomationScanResult
    var cursors: [String: AutomationScanCursor]
    var observations: [String: AutomationRolloutObservation]
    var authoritativeAutomationIds: Set<String>
    var comparableAutomationIds: Set<String>
}

private struct AutomationRolloutSnapshot {
    var directoryMetadata: [URL: AutomationRolloutFileMetadata]
    var files: [URL]
    var metadata: [URL: AutomationRolloutFileMetadata]
}

private func captureAutomationRolloutSnapshot(
    in directory: URL,
    fileSystem: any AutomationRolloutFileSystem
) throws -> AutomationRolloutSnapshot {
    guard let directoryBefore = try fileSystem.directoryMetadata(for: directory) else {
        throw StoreError.validation("Automation rollout directory metadata is unavailable.")
    }
    let files = try fileSystem.discover(in: directory)
    var metadata: [URL: AutomationRolloutFileMetadata] = [:]
    for file in files {
        guard let value = try fileSystem.metadata(for: file), value.identity != "0:0" else {
            throw StoreError.validation("Automation rollout metadata is unavailable.")
        }
        metadata[file] = value
    }
    guard let directoryAfter = try fileSystem.directoryMetadata(for: directory), directoryAfter == directoryBefore else {
        throw StoreError.validation("Automation rollout directory changed during discovery.")
    }
    let canonicalRoot = directory.standardizedFileURL.resolvingSymlinksInPath()
    var directories: Set<URL> = [canonicalRoot]
    for file in files {
        var parent = file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        while parent.path.hasPrefix(canonicalRoot.path + "/"), parent != canonicalRoot {
            directories.insert(parent)
            parent.deleteLastPathComponent()
        }
    }
    var directoryMetadata: [URL: AutomationRolloutFileMetadata] = [canonicalRoot: directoryAfter]
    for candidate in directories where candidate != canonicalRoot {
        guard let value = try fileSystem.directoryMetadata(for: candidate) else {
            throw StoreError.validation("Automation rollout subdirectory metadata is unavailable.")
        }
        directoryMetadata[candidate] = value
    }
    return AutomationRolloutSnapshot(directoryMetadata: directoryMetadata, files: files, metadata: metadata)
}

private func automationRolloutSnapshotIsStable(
    _ snapshot: AutomationRolloutSnapshot,
    in directory: URL,
    fileSystem: any AutomationRolloutFileSystem
) -> Bool {
    for (candidate, expected) in snapshot.directoryMetadata {
        guard let actual = try? fileSystem.directoryMetadata(for: candidate), actual == expected else { return false }
    }
    for file in snapshot.files {
        guard let expected = snapshot.metadata[file],
              let actual = try? fileSystem.metadata(for: file),
              actual == expected else { return false }
    }
    return true
}

private func incrementalAutomationScan(
    snapshot: AutomationRolloutSnapshot,
    routes: [CodexAutomationRoute],
    cursors: [String: AutomationScanCursor],
    observations: [String: AutomationRolloutObservation],
    bootstrapCandidateSessionIds: Set<String>?,
    maximumFilesToRead: Int?,
    now: Date,
    fileSystem: any AutomationRolloutFileSystem,
    metrics: any RuntimeMetricsRecording
) -> IncrementalAutomationScan {
    let routeIds = Set(routes.map(\.automationId))
    guard !routeIds.isEmpty else {
        metrics.recordAutomationScan(filesEnumerated: 0, filesOpened: 0, rolloutBytesRead: 0)
        return IncrementalAutomationScan(
            scan: CodexAutomationScanResult(runs: [], candidateFileCount: 0, skippedFileCount: 0, readFileCount: 0),
            cursors: cursors,
            observations: observations,
            authoritativeAutomationIds: [],
            comparableAutomationIds: []
        )
    }
    var files = snapshot.files
    let candidateCount = files.count
    var skipped = 0
    if let lowerBound = sessionIdLowerBound(from: routes) {
        files = files.filter { file in
            guard let id = rolloutSessionId(from: file), id < lowerBound else { return true }
            skipped += 1
            return false
        }
    }
    if let maximumFilesToRead, files.count > maximumFilesToRead {
        let metadata = snapshot.metadata
        files.sort {
            let lhs = metadata[$0]?.modificationStamp ?? 0
            let rhs = metadata[$1]?.modificationStamp ?? 0
            return lhs == rhs ? $0.path > $1.path : lhs > rhs
        }
        skipped += files.count - maximumFilesToRead
        files = Array(files.prefix(maximumFilesToRead)).sorted { $0.path < $1.path }
    }
    let metadataBefore = snapshot.metadata
    let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)
    var nextCursors = cursors
    var nextObservations = observations
    var authoritativeIds = Set<String>()
    var comparableIds = Set<String>()
    var runs: [CodexAutomationRunResult] = []
    var bytesRead: UInt64 = 0
    var filesOpened = 0
    var identitiesRead = Set<String>()
    var bootstrapCompletionStamps: [String: String] = [:]
    var bootstrapAuthorityUnavailable = false

    for route in routes {
        guard let cursor = cursors[route.automationId], cursor.invalidatedAt == nil else { continue }
        guard let file = files.first(where: { metadataBefore[$0]?.identity == cursor.rolloutIdentity }) else {
            var invalidated = cursor
            invalidated.invalidationReason = "missingOrReplacement"
            invalidated.invalidatedAt = DateCodec.iso(now)
            invalidated.updatedAt = DateCodec.iso(now)
            invalidated.matchWindowStartedAt = nil
            invalidated.lastMatchAt = nil
            invalidated.matchedNonemptyCompletion = false
            nextCursors[route.automationId] = invalidated
            continue
        }
        let result = reader.read(file: file, routeIds: routeIds, cursor: cursor, now: now, expectedMetadata: metadataBefore[file])
        bytesRead &+= result.bytesRead
        if result.bytesRead > 0 { filesOpened += 1 }
        identitiesRead.insert(cursor.rolloutIdentity)
        guard result.classification == .valid, let next = result.cursor else {
            if let invalidated = result.cursor { nextCursors[route.automationId] = invalidated }
            continue
        }
        nextCursors[route.automationId] = next
        authoritativeIds.insert(route.automationId)
        comparableIds.insert(route.automationId)
        runs.append(contentsOf: result.runs)
        for run in result.runs where run.automationId != route.automationId {
            nextCursors[run.automationId] = cursorByTransferringParserContinuity(
                from: next,
                preservingEvidenceFrom: nextCursors[run.automationId]
            )
        }
    }

    // Bootstrap routes without a usable cursor from candidate files. This is
    // also the conservative replacement/new-rollout path; authority remains
    // legacy for that pass and the new cursor is committed only afterward.
    let routedSessionIds = Set(cursors.values.compactMap(\.rolloutSessionId))
    let eligibleBootstrapSessionIds = bootstrapCandidateSessionIds.map { $0.union(routedSessionIds) }
    for file in files {
        guard let metadata = metadataBefore[file], !identitiesRead.contains(metadata.identity) else { continue }
        if let eligibleBootstrapSessionIds,
           let sessionId = rolloutSessionId(from: file),
           !eligibleBootstrapSessionIds.contains(sessionId) {
            continue
        }
        let routeFingerprint = automationRouteSetFingerprint(routeIds)
        let priorObservation = observations[metadata.identity]
        let observedCursor: AutomationScanCursor?
        if let priorObservation,
           priorObservation.routeSetFingerprint == routeFingerprint,
           priorObservation.classification == IncrementalAutomationReadClassification.valid.rawValue {
            observedCursor = automationCursor(from: priorObservation)
        } else {
            observedCursor = nil
        }
        if let priorObservation,
           priorObservation.routeSetFingerprint == routeFingerprint,
           priorObservation.classification != IncrementalAutomationReadClassification.valid.rawValue,
           priorObservation.classification != IncrementalAutomationReadClassification.unavailable.rawValue,
           priorObservation.observedFileSize == metadata.size,
           priorObservation.observedModificationStamp == metadata.modificationStamp,
           priorObservation.observedChangeStamp == metadata.changeStamp {
            bootstrapAuthorityUnavailable = true
            continue
        }
        let result = reader.read(
            file: file,
            routeIds: routeIds,
            cursor: observedCursor,
            now: now,
            expectedMetadata: metadata
        )
        bytesRead &+= result.bytesRead
        if result.bytesRead > 0 { filesOpened += 1 }
        guard result.classification == .valid, let next = result.cursor else {
            bootstrapAuthorityUnavailable = true
            nextObservations[metadata.identity] = stableAutomationObservation(
                metadata: metadata,
                cursor: result.cursor,
                classification: result.classification,
                routeSetFingerprint: routeFingerprint,
                prior: priorObservation,
                now: now
            )
            continue
        }
        runs.append(contentsOf: result.runs)
        if result.runs.isEmpty {
            nextObservations[metadata.identity] = stableAutomationObservation(
                metadata: metadata,
                cursor: next,
                classification: .valid,
                routeSetFingerprint: routeFingerprint,
                prior: priorObservation,
                now: now
            )
        } else {
            nextObservations[metadata.identity] = nil
        }
        for run in result.runs {
            let stamp = run.completedAt ?? ""
            if bootstrapCompletionStamps[run.automationId] == nil || stamp >= (bootstrapCompletionStamps[run.automationId] ?? "") {
                nextCursors[run.automationId] = cursorByTransferringParserContinuity(
                    from: next,
                    preservingEvidenceFrom: nextCursors[run.automationId]
                )
                bootstrapCompletionStamps[run.automationId] = stamp
            }
            if cursors[run.automationId] == nil {
                comparableIds.insert(run.automationId)
            }
        }
    }

    nextObservations = prunedAutomationObservations(
        nextObservations,
        retaining: Set(snapshot.metadata.values.map(\.identity))
    )
    if bootstrapAuthorityUnavailable {
        authoritativeIds.removeAll()
        comparableIds.removeAll()
    } else {
        // A complete valid pass also proves an empty incremental decision for
        // routes that have no rollout file. Historical or inactive routes can
        // legitimately remain in state after their rollout disappears; they
        // must not force shadow mode to reread every unrelated JSONL forever.
        comparableIds.formUnion(routeIds)
    }
    metrics.recordAutomationScan(filesEnumerated: candidateCount, filesOpened: filesOpened, rolloutBytesRead: bytesRead)
    return IncrementalAutomationScan(
        scan: CodexAutomationScanResult(
            runs: runs.sorted { ($0.completedAt ?? "", $0.sessionId) < ($1.completedAt ?? "", $1.sessionId) },
            candidateFileCount: candidateCount,
            skippedFileCount: skipped,
            readFileCount: filesOpened
        ),
        cursors: nextCursors,
        observations: nextObservations,
        authoritativeAutomationIds: authoritativeIds,
        comparableAutomationIds: comparableIds
    )
}

private func cursorByTransferringParserContinuity(
    from source: AutomationScanCursor,
    preservingEvidenceFrom target: AutomationScanCursor?
) -> AutomationScanCursor {
    var projected = source
    guard let target, target.rolloutIdentity == source.rolloutIdentity else {
        projected.discoveredAt = source.updatedAt
        projected.matchWindowStartedAt = nil
        projected.lastMatchAt = nil
        projected.lastMismatchAt = nil
        projected.matchedNonemptyCompletion = false
        projected.invalidationReason = nil
        projected.invalidatedAt = nil
        return projected
    }
    projected.discoveredAt = target.discoveredAt
    projected.matchWindowStartedAt = target.matchWindowStartedAt
    projected.lastMatchAt = target.lastMatchAt
    projected.lastMismatchAt = target.lastMismatchAt
    projected.matchedNonemptyCompletion = target.matchedNonemptyCompletion
    projected.invalidationReason = target.invalidationReason
    projected.invalidatedAt = target.invalidatedAt
    return projected
}

private func automationCursor(from observation: AutomationRolloutObservation) -> AutomationScanCursor {
    AutomationScanCursor(
        rolloutIdentity: observation.rolloutIdentity,
        committedByteOffset: observation.committedByteOffset,
        lastCompleteTurnId: nil,
        discoveredAt: observation.updatedAt,
        updatedAt: observation.updatedAt,
        observedFileSize: observation.observedFileSize,
        observedModificationStamp: observation.observedModificationStamp,
        observedChangeStamp: observation.observedChangeStamp,
        committedBoundaryFingerprint: observation.committedBoundaryFingerprint,
        committedBoundaryLength: observation.committedBoundaryLength,
        continuityEvidenceVersion: observation.continuityEvidenceVersion,
        rolloutSessionId: observation.rolloutSessionId,
        pendingAutomationId: observation.pendingAutomationId
    )
}

private func automationObservation(
    metadata: AutomationRolloutFileMetadata,
    cursor: AutomationScanCursor?,
    classification: IncrementalAutomationReadClassification,
    routeSetFingerprint: String,
    now: Date
) -> AutomationRolloutObservation {
    AutomationRolloutObservation(
        rolloutIdentity: metadata.identity,
        committedByteOffset: cursor?.committedByteOffset ?? 0,
        observedFileSize: metadata.size,
        observedModificationStamp: metadata.modificationStamp,
        observedChangeStamp: metadata.changeStamp,
        committedBoundaryFingerprint: cursor?.committedBoundaryFingerprint,
        committedBoundaryLength: cursor?.committedBoundaryLength,
        continuityEvidenceVersion: cursor?.continuityEvidenceVersion,
        rolloutSessionId: cursor?.rolloutSessionId,
        pendingAutomationId: cursor?.pendingAutomationId,
        classification: classification.rawValue,
        routeSetFingerprint: routeSetFingerprint,
        updatedAt: DateCodec.iso(now)
    )
}

private func stableAutomationObservation(
    metadata: AutomationRolloutFileMetadata,
    cursor: AutomationScanCursor?,
    classification: IncrementalAutomationReadClassification,
    routeSetFingerprint: String,
    prior: AutomationRolloutObservation?,
    now: Date
) -> AutomationRolloutObservation {
    let candidate = automationObservation(
        metadata: metadata,
        cursor: cursor,
        classification: classification,
        routeSetFingerprint: routeSetFingerprint,
        now: now
    )
    guard let prior else { return candidate }
    var normalized = prior
    normalized.updatedAt = candidate.updatedAt
    return normalized == candidate ? prior : candidate
}

private func automationRouteSetFingerprint(_ routeIds: Set<String>) -> String {
    automationNoncontentFingerprint(Data(routeIds.sorted().joined(separator: "\u{0}").utf8))
}

private func automationNoncontentFingerprint(_ data: Data) -> String {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in data { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
    return String(hash, radix: 16)
}

private func prunedAutomationObservations(
    _ observations: [String: AutomationRolloutObservation],
    retaining identities: Set<String>
) -> [String: AutomationRolloutObservation] {
    let eligible = observations.filter { identity, _ in identities.contains(identity) }
    let sorted = eligible.sorted { lhs, rhs in
            lhs.value.updatedAt == rhs.value.updatedAt ? lhs.key < rhs.key : lhs.value.updatedAt > rhs.value.updatedAt
        }
    let bounded = Array(sorted.prefix(128)).map { ($0.key, $0.value) }
    return Dictionary(uniqueKeysWithValues: bounded)
}

private func latestActionableAutomationRuns(
    _ runs: [CodexAutomationRunResult],
    routes: [CodexAutomationRoute]
) -> [String: CodexAutomationRunResult] {
    let watermarks = Dictionary(uniqueKeysWithValues: routes.map { ($0.automationId, $0.lastDeliveredSessionId) })
    return Dictionary(
        runs.filter { watermarks[$0.automationId] ?? nil != $0.sessionId }.map { ($0.automationId, $0) },
        uniquingKeysWith: { _, latest in latest }
    )
}

private struct NormalizedAutomationDecision: Equatable {
    var automationId: String
    var sessionId: String
    var completedAt: String?
    var message: String
}

private func normalizedAutomationDecision(_ run: CodexAutomationRunResult?) -> NormalizedAutomationDecision? {
    run.map {
        NormalizedAutomationDecision(
            automationId: $0.automationId,
            sessionId: $0.sessionId,
            completedAt: $0.completedAt,
            message: sanitizedAutomationMessage($0.message)
        )
    }
}

/// Reads the automation's declared heartbeat target thread from
/// `<automations>/<id>/automation.toml`. Returns nil when the file is
/// missing or declares no non-empty `target_thread_id` (legacy cron
/// automations), in which case the route's registry thread carries no
/// Codex session until a reply-to-digest turn creates one.
internal func automationHeartbeatTargetThreadId(automationsDir: URL, automationId: String) -> String? {
    let file = automationsDir.appendingPathComponent("\(automationId)/automation.toml")
    guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
    let target = tomlScalarValues(from: text)["target_thread_id"]?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let target, !target.isEmpty else { return nil }
    return target
}

/// A route is stale when its last delivered run — or, never delivered, its
/// creation — is older than the threshold. An unparseable basis stamp fails
/// open (not stale), matching the thread-expiry convention.
internal func codexAutomationRouteIsStale(_ route: CodexAutomationRoute, staleAfterMs: Int, now: Date) -> Bool {
    guard let basis = DateCodec.parse(route.lastDeliveredAt ?? route.createdAt) else { return false }
    return now.timeIntervalSince(basis) * 1_000 > Double(staleAfterMs)
}

internal func staleAutomationWarningText(route: CodexAutomationRoute, now: Date) -> String {
    let age = plainWordsRelativeAge(of: route.lastDeliveredAt ?? route.createdAt, now: now)
    return "⚠️ 【\(route.name)】 hasn't produced a run since \(age). Check /codex automations or the Codex app."
}

/// Sends at most ONE staleness warning per route per episode: the
/// `staleWarnedAt` stamp is persisted **before** the send (the same
/// at-most-once bias as delivery — a crash or sink failure after the stamp
/// loses the warning for this episode rather than risking repeats, because
/// the forward-biased merge would resurrect a rolled-back stamp anyway).
/// A successful delivery clears the stamp and re-arms the alarm.
@discardableResult
internal func warnStaleAutomationRoutesOnce(
    stores: RuntimeStores,
    staleAfterMs: Int,
    now: Date = Date(),
    applyStateMutation: BridgeStateMutationApplier? = nil,
    sendWarning: (_ route: CodexAutomationRoute, _ text: String) async throws -> Void
) async throws -> Int {
    let applyMutation: BridgeStateMutationApplier = applyStateMutation ?? { mutation in
        try stores.state.update { state in mutation(&state) }
    }
    let routes = try stores.state.load().automationRoutes ?? []
    var warnedCount = 0
    for route in routes where route.staleWarnedAt == nil && codexAutomationRouteIsStale(route, staleAfterMs: staleAfterMs, now: now) {
        let stamp = DateCodec.iso(now)
        let persisted = try applyMutation { state in
            guard let index = state.automationRoutes?.firstIndex(where: { $0.automationId == route.automationId }) else { return }
            guard state.automationRoutes?[index].staleWarnedAt == nil else { return }
            state.automationRoutes?[index].staleWarnedAt = stamp
        }
        // If the stamp did not persist visibly (a concurrent save already
        // warned or a delivery landed), skip rather than double-warning.
        guard persisted.automationRoutes?.first(where: { $0.automationId == route.automationId })?.staleWarnedAt == stamp else { continue }
        try await sendWarning(route, staleAutomationWarningText(route: route, now: now))
        warnedCount += 1
    }
    return warnedCount
}

/// Restores a route's delivery watermark after a failed send so the run is
/// retried on a later poll. Best effort: if the rollback save itself fails,
/// the watermark stays advanced, which degrades to the documented crash case
/// (the message is lost, the recipient is never double-texted).
private func rollBackAutomationDeliveryWatermark(
    applyMutation: BridgeStateMutationApplier,
    priorRoute: CodexAutomationRoute,
    failedRun: CodexAutomationRunResult,
    attemptedDeliveredAt: String
) throws {
    // The rollback must carry the newest lastDeliveredAt to win the
    // forward-biased automation-route merge applied on every state save.
    let deliveredAt = [priorRoute.lastDeliveredAt, attemptedDeliveredAt].compactMap { $0 }.max() ?? attemptedDeliveredAt
    let seenSessionId: String
    let deliveredSessionId: String
    if let priorDelivered = priorRoute.lastDeliveredSessionId {
        seenSessionId = priorRoute.lastSeenSessionId ?? priorDelivered
        deliveredSessionId = priorDelivered
    } else {
        // Delivery ids never merge back to nil, so a never-delivered route
        // gets a placeholder that cannot match a real run id and whose base
        // session id keeps the failed session inside future scan bounds.
        let placeholder = "\(baseSessionId(failedRun.sessionId))#send-failed"
        seenSessionId = placeholder
        deliveredSessionId = placeholder
    }
    _ = try applyMutation { state in
        guard let index = state.automationRoutes?.firstIndex(where: { $0.automationId == failedRun.automationId }) else { return }
        state.automationRoutes?[index].lastSeenSessionId = seenSessionId
        state.automationRoutes?[index].lastDeliveredSessionId = deliveredSessionId
        state.automationRoutes?[index].lastDeliveredAt = deliveredAt
    }
}

// MARK: - Out-of-band adoption (Phase 5 Task 3)

/// How often the bridge re-scans `~/.codex/automations` for out-of-band
/// automations (agent-created via CLI/files, or made in the Codex app)
/// that have no route yet — once per few minutes, not per tick.
internal let codexAutomationAdoptionScanIntervalMs = 5 * 60 * 1_000

internal func adoptedAutomationAnnouncementText(_ route: CodexAutomationRoute) -> String {
    "Watching new automation 【\(route.name)】 — results will arrive here."
}

/// Adopts ACTIVE on-disk automations that have no route in state, creating
/// routes to the primary/trusted recipient exactly like bridge-created
/// ones. Inactive/paused automations and bridge-smoke test artifacts are
/// ignored. Mutations go through `applyStateMutation` — the bridge helper
/// passes its state-box-aware applier (mutateStateAndSave) so the very
/// same automation-forwarding pass sees the new routes; a route is only
/// reported adopted when it is visible in the persisted state.
internal func adoptOutOfBandAutomationRoutes(
    automationsDir: URL,
    stores: RuntimeStores,
    recipient: String,
    service: String = "iMessage",
    now: Date = Date(),
    applyStateMutation: BridgeStateMutationApplier? = nil
) throws -> [CodexAutomationRoute] {
    let applyMutation: BridgeStateMutationApplier = applyStateMutation ?? { mutation in
        try stores.state.update { state in mutation(&state) }
    }
    let existingIds = Set((try stores.state.load().automationRoutes ?? []).map(\.automationId))
    var adopted: [CodexAutomationRoute] = []
    let candidates = automationFileSummaries(in: automationsDir)
        .filter { $0.status == "ACTIVE" && !existingIds.contains($0.id) && !isBridgeSmokeAutomation($0) }
        .sorted { $0.id < $1.id }
    for summary in candidates {
        let metadata = automationMetadata(at: URL(fileURLWithPath: summary.path))
        let route = CodexAutomationRoute(
            automationId: summary.id,
            name: summary.name,
            recipient: recipient,
            service: service,
            createdFromGuid: nil,
            createdFromRowId: nil,
            createdAt: metadata?.createdAt ?? DateCodec.iso(now)
        )
        let persisted = try applyMutation { state in
            state.upsertAutomationRoute(route)
        }
        guard persisted.automationRoutes?.contains(where: { $0.automationId == route.automationId }) == true else { continue }
        adopted.append(route)
    }
    return adopted
}

internal func completedCodexAutomationRunScan(
    in sessionsDir: URL,
    routes: [CodexAutomationRoute],
    options: CodexAutomationScanOptions? = nil,
    metrics: any RuntimeMetricsRecording = NoopRuntimeMetricsRecorder.shared
) -> CodexAutomationScanResult {
    let routeIds = Set(routes.map(\.automationId))
    guard !routeIds.isEmpty else {
        metrics.recordAutomationScan(filesEnumerated: 0, filesOpened: 0, rolloutBytesRead: 0)
        return CodexAutomationScanResult(runs: [], candidateFileCount: 0, skippedFileCount: 0, readFileCount: 0)
    }
    var scanOptions = options ?? CodexAutomationScanOptions()
    if scanOptions.sessionIdLowerBound == nil {
        scanOptions.sessionIdLowerBound = sessionIdLowerBound(from: routes)
    }
    let files = scanOptions.candidateFiles ?? codexSessionFiles(in: sessionsDir)
    var filesToRead: [URL] = []
    var skippedFileCount = 0
    for file in files {
        if let sessionIdLowerBound = scanOptions.sessionIdLowerBound,
           let sessionId = rolloutSessionId(from: file),
           sessionId < sessionIdLowerBound {
            skippedFileCount += 1
            continue
        }
        filesToRead.append(file)
    }
    if let maximumFilesToRead = scanOptions.maximumFilesToRead, filesToRead.count > maximumFilesToRead {
        skippedFileCount += filesToRead.count - maximumFilesToRead
        if let stamps = scanOptions.capturedModificationStamps {
            filesToRead = Array(filesToRead.sorted {
                let lhs = stamps[$0.path] ?? 0
                let rhs = stamps[$1.path] ?? 0
                return lhs == rhs ? $0.path > $1.path : lhs > rhs
            }.prefix(maximumFilesToRead)).sorted { $0.path < $1.path }
        } else {
            filesToRead = mostRecentlyModifiedFiles(filesToRead, limit: maximumFilesToRead)
        }
    }

    var runs: [CodexAutomationRunResult] = []
    var filesOpened = 0
    var rolloutBytesRead: UInt64 = 0
    for file in filesToRead {
        if let run = completedCodexAutomationRun(
            in: file,
            routeIds: routeIds,
            maximumBytes: scanOptions.capturedFileSizes?[file.path],
            onRead: { byteCount in
            filesOpened += 1
            rolloutBytesRead &+= UInt64(byteCount)
            }
        ) {
            runs.append(run)
        }
    }
    metrics.recordAutomationScan(
        filesEnumerated: files.count,
        filesOpened: filesOpened,
        rolloutBytesRead: rolloutBytesRead
    )
    return CodexAutomationScanResult(
        runs: runs.sorted { $0.completedAt ?? "" < $1.completedAt ?? "" },
        candidateFileCount: files.count,
        skippedFileCount: skippedFileCount,
        readFileCount: filesToRead.count
    )
}

internal func completedCodexAutomationRun(in file: URL, routeIds: Set<String>) -> CodexAutomationRunResult? {
    completedCodexAutomationRun(in: file, routeIds: routeIds, onRead: { _ in })
}

private func completedCodexAutomationRun(
    in file: URL,
    routeIds: Set<String>,
    maximumBytes: UInt64? = nil,
    onRead: (Int) -> Void
) -> CodexAutomationRunResult? {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
    defer { try? handle.close() }

    var sessionId: String?
    var pendingAutomationId: String?
    var runs: [CodexAutomationRunResult] = []

    let data: Data
    if let maximumBytes, maximumBytes <= UInt64(Int.max) {
        data = (try? handle.read(upToCount: Int(maximumBytes))) ?? Data()
    } else {
        data = handle.readDataToEndOfFile()
    }
    onRead(data.count)
    guard let text = String(data: data, encoding: .utf8) else { return nil }
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        guard let object = parseJSONObjectLine(String(line)) else { continue }
        let type = object["type"] as? String
        let payload = object["payload"] as? [String: Any]
        if type == "session_meta" {
            sessionId = payload?["id"] as? String ?? sessionId
            continue
        }
        if isCodexUserMessageObject(object) {
            pendingAutomationId = automationIdInUserMessageObject(object, routeIds: routeIds)
            continue
        }
        guard let taskPayload = taskCompletePayload(in: object),
              let automationId = pendingAutomationId,
              let sessionId else {
            continue
        }
        pendingAutomationId = nil
        guard let finalMessage = taskPayload["last_agent_message"] as? String else { continue }
        let cleaned = sanitizedAutomationMessage(finalMessage)
        guard !cleaned.isEmpty else { continue }
        let runSessionId: String
        if let turnId = taskPayload["turn_id"] as? String, !turnId.isEmpty {
            runSessionId = "\(sessionId)#\(turnId)"
        } else {
            runSessionId = sessionId
        }
        runs.append(CodexAutomationRunResult(
            automationId: automationId,
            sessionId: runSessionId,
            completedAt: object["timestamp"] as? String,
            message: cleaned,
            path: file.path
        ))
    }

    return runs.sorted { $0.completedAt ?? "" < $1.completedAt ?? "" }.last
}

internal func automationMetadata(at url: URL) -> (id: String, name: String, createdAt: String?)? {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
    let values = tomlScalarValues(from: text)
    guard let id = values["id"], let name = values["name"] else { return nil }
    let createdAt: String?
    if let milliseconds = values["created_at"], let value = TimeInterval(milliseconds) {
        createdAt = DateCodec.iso(Date(timeIntervalSince1970: value / 1000))
    } else {
        createdAt = nil
    }
    return (id, name, createdAt)
}

package func activeBridgeSmokeAutomations(in automationsDir: URL) -> [CodexAutomationFileSummary] {
    automationFileSummaries(in: automationsDir)
        .filter { summary in
            isBridgeSmokeAutomation(summary) && summary.status != "INACTIVE"
        }
        .sorted { lhs, rhs in
            if lhs.id == rhs.id { return lhs.path < rhs.path }
            return lhs.id < rhs.id
        }
}

package func bridgeSmokeAutomationStatusText(_ summaries: [CodexAutomationFileSummary]) -> String {
    guard !summaries.isEmpty else {
        return "No active bridge smoke automations found."
    }
    let detail = summaries.prefix(8).map { summary in
        "\(summary.id) status \(summary.status) path \(summary.path)"
    }.joined(separator: "; ")
    let suffix = summaries.count > 8 ? "; ... \(summaries.count - 8) more" : ""
    return "warning: \(summaries.count) active bridge smoke automation(s): \(detail)\(suffix)"
}

package func deactivateActiveBridgeSmokeAutomations(in automationsDir: URL, dryRun: Bool) throws -> BridgeSmokeAutomationCleanupResult {
    let targets = activeBridgeSmokeAutomations(in: automationsDir)
    guard !dryRun else {
        return BridgeSmokeAutomationCleanupResult(dryRun: true, targets: targets, changedPaths: [])
    }
    var changedPaths: [String] = []
    for target in targets {
        let file = URL(fileURLWithPath: target.path)
        let text = try String(contentsOf: file, encoding: .utf8)
        let updated = automationTomlSettingStatusInactive(text)
        if updated != text {
            try updated.data(using: .utf8)?.write(to: file, options: .atomic)
            changedPaths.append(target.path)
        }
    }
    return BridgeSmokeAutomationCleanupResult(dryRun: false, targets: targets, changedPaths: changedPaths)
}

package func bridgeSmokeAutomationCleanupStatusText(_ result: BridgeSmokeAutomationCleanupResult) -> String {
    guard !result.targets.isEmpty else {
        return "No active bridge smoke automations found."
    }
    let ids = result.targets.map(\.id).joined(separator: ", ")
    if result.dryRun {
        return "Dry run: would mark \(result.targets.count) active bridge smoke automation(s) inactive: \(ids)"
    }
    return "Marked \(result.changedPaths.count)/\(result.targets.count) active bridge smoke automation(s) inactive: \(ids)"
}

private func codexSessionFiles(in sessionsDir: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: sessionsDir,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else { return [] }
    var files: [URL] = []
    for case let file as URL in enumerator where file.pathExtension == "jsonl" && file.lastPathComponent.hasPrefix("rollout-") {
        files.append(file)
    }
    return files.sorted {
        let left = rolloutSessionId(from: $0) ?? $0.path
        let right = rolloutSessionId(from: $1) ?? $1.path
        return left < right
    }
}

private func automationFileSummaries(in automationsDir: URL) -> [CodexAutomationFileSummary] {
    guard let entries = try? FileManager.default.contentsOfDirectory(
        at: automationsDir,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else { return [] }
    return entries.compactMap { entry in
        let file = entry.appendingPathComponent("automation.toml")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let values = tomlScalarValues(from: text)
        guard let id = values["id"], let name = values["name"] else { return nil }
        let status = (values["status"] ?? "ACTIVE")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        return CodexAutomationFileSummary(id: id, name: name, status: status.isEmpty ? "ACTIVE" : status, path: file.path)
    }
}

private func isBridgeSmokeAutomation(_ summary: CodexAutomationFileSummary) -> Bool {
    summary.id.hasPrefix("bridge-smoke-test") ||
        summary.name.localizedCaseInsensitiveContains("Bridge Smoke Test")
}

private func automationTomlSettingStatusInactive(_ text: String) -> String {
    var replaced = false
    var lines = text.components(separatedBy: .newlines).map { line -> String in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("status"), let equals = line.firstIndex(of: "=") else {
            return line
        }
        replaced = true
        let prefix = line[..<equals].trimmingCharacters(in: .whitespaces)
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        return "\(leading)\(prefix) = \"INACTIVE\""
    }
    if !replaced {
        if lines.last == "" {
            lines.insert(#"status = "INACTIVE""#, at: max(0, lines.count - 1))
        } else {
            lines.append(#"status = "INACTIVE""#)
        }
    }
    return lines.joined(separator: "\n")
}

/// Heartbeat automations (Codex 0.140+) append each run as a new turn to one
/// long-lived rollout file whose name keeps its original session id, so
/// "newest session id" is not "most recently active". When the read budget
/// forces a choice, keep the most recently modified files rather than the
/// files with the lexicographically newest session ids; otherwise an actively
/// appended heartbeat thread permanently falls out of the read window once
/// enough newer sessions exist.
private func mostRecentlyModifiedFiles(_ files: [URL], limit: Int) -> [URL] {
    guard files.count > limit else { return files }
    let stamped = files.map { file -> (file: URL, modifiedAt: Date) in
        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return (file, date ?? .distantPast)
    }
    let kept = stamped
        .sorted { lhs, rhs in
            if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
            return lhs.file.path > rhs.file.path
        }
        .prefix(limit)
    let keptPaths = Set(kept.map(\.file.path))
    // Preserve the caller's session-id read order for the surviving files.
    return files.filter { keptPaths.contains($0.path) }
}

private func sessionIdLowerBound(from routes: [CodexAutomationRoute]) -> String? {
    let deliveredSessionIds = routes.compactMap(\.lastDeliveredSessionId).map(baseSessionId)
    guard deliveredSessionIds.count == routes.count else { return nil }
    return deliveredSessionIds.min()
}

private func baseSessionId(_ deliveryId: String) -> String {
    String(deliveryId.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? Substring(deliveryId))
}

private func rolloutSessionId(from file: URL) -> String? {
    let basename = file.deletingPathExtension().lastPathComponent
    guard basename.hasPrefix("rollout-") else { return nil }
    let tail = basename.dropFirst("rollout-".count)
    guard tail.count >= 36 else { return nil }
    let candidate = String(tail.suffix(36))
    let pattern = #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#
    return candidate.range(of: pattern, options: .regularExpression) == nil ? nil : candidate.lowercased()
}

internal func isCodexUserMessageObject(_ object: [String: Any]) -> Bool {
    let type = object["type"] as? String
    let payload = object["payload"] as? [String: Any]
    if type == "event_msg", payload?["type"] as? String == "user_message" {
        return true
    }
    return type == "response_item" &&
        payload?["type"] as? String == "message" &&
        payload?["role"] as? String == "user"
}

internal func automationIdInUserMessageObject(_ object: [String: Any], routeIds: Set<String>) -> String? {
    let payload = object["payload"] as? [String: Any]
    if object["type"] as? String == "event_msg" {
        return automationIdInObject(payload?["message"] ?? "", routeIds: routeIds)
    }
    return automationIdInObject(payload?["content"] ?? "", routeIds: routeIds)
}

internal func taskCompletePayload(in object: [String: Any]) -> [String: Any]? {
    let type = object["type"] as? String
    let payload = object["payload"] as? [String: Any]
    if type == "task_complete" {
        return payload
    }
    if type == "event_msg", payload?["type"] as? String == "task_complete" {
        return payload
    }
    return nil
}

private func automationIdInObject(_ value: Any, routeIds: Set<String>) -> String? {
    if let string = value as? String {
        return automationId(in: string, routeIds: routeIds)
    }
    if let array = value as? [Any] {
        for item in array {
            if let id = automationIdInObject(item, routeIds: routeIds) { return id }
        }
    }
    if let object = value as? [String: Any] {
        for item in object.values {
            if let id = automationIdInObject(item, routeIds: routeIds) { return id }
        }
    }
    return nil
}

private func automationId(in text: String, routeIds: Set<String>) -> String? {
    // Tag-form attribution is only trusted inside a real heartbeat envelope:
    // trusted-sender chat text lands verbatim in rollout user messages, so a
    // pasted/quoted <automation_id> line would otherwise advance the route
    // watermark to the quoting session and orphan the heartbeat thread.
    let looksLikeHeartbeatEnvelope = text.range(of: "<heartbeat>", options: .caseInsensitive) != nil
    for line in text.components(separatedBy: .newlines) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("automation id:") {
            let id = trimmed.dropFirst("automation id:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if routeIds.contains(id) { return id }
            continue
        }
        // Heartbeat automation runs (Codex 0.140+) mark the run inside a
        // <heartbeat> envelope with a tag line instead of the header line:
        //   <automation_id>morning-news-and-weather-digest</automation_id>
        if looksLikeHeartbeatEnvelope, lowered.hasPrefix("<automation_id>"), lowered.hasSuffix("</automation_id>") {
            let id = trimmed
                .dropFirst("<automation_id>".count)
                .dropLast("</automation_id>".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if routeIds.contains(id) { return id }
        }
    }
    return nil
}

private func tomlScalarValues(from text: String) -> [String: String] {
    var values: [String: String] = [:]
    for rawLine in text.components(separatedBy: .newlines) {
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !line.hasPrefix("#"), let equal = line.firstIndex(of: "=") else { continue }
        let key = line[..<equal].trimmingCharacters(in: .whitespacesAndNewlines)
        var value = line[line.index(after: equal)...].trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value.removeFirst()
            value.removeLast()
        }
        values[key] = value
    }
    return values
}
