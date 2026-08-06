import Foundation

package struct BridgeRepairOptions: Equatable, Sendable {
    package var dryRun: Bool
    package var replay: Bool
    package var maxReplay: Int
    package var reloadLaunchAgents: Bool

    package init(dryRun: Bool = false, replay: Bool = true, maxReplay: Int = 50, reloadLaunchAgents: Bool = true) {
        self.dryRun = dryRun
        self.replay = replay
        self.maxReplay = max(0, maxReplay)
        self.reloadLaunchAgents = reloadLaunchAgents
    }
}

package struct MissedMessageReplayPlan: Equatable, Sendable {
    package var recoverableRows: [Int64]
    package var missedRows: [Int64]
    package var replayRows: [Int64]
    package var replayBatch: PendingBatch?
}

package struct BridgeRepairReport: Equatable, Sendable {
    package var dryRun: Bool
    package var staleJobRecovered: Bool
    package var staleJobThreadId: String?
    package var staleJobTurnId: String?
    package var helperLaunchAgentState: LaunchAgentLoadState
    package var permissionBrokerLaunchAgentState: LaunchAgentLoadState
    package var missedMessageRowIds: [Int64]
    package var replayRowIds: [Int64]
    package var replayStaged: Bool
    package var cursorAdvancedTo: Int64?
    package var reloadError: String?
    package var summary: String
}

package typealias LaunchAgentStateProvider = () async -> (LaunchAgentLoadState, LaunchAgentLoadState)
package typealias LaunchAgentReloader = () async throws -> Void
package typealias ProcessRunningChecker = (Int32) -> Bool

package func runBridgeRepair(
    paths: RuntimePaths = .current(),
    stores: RuntimeStores? = nil,
    options: BridgeRepairOptions = BridgeRepairOptions(),
    makeSource: ((BridgeConfig) -> MessageSource)? = nil,
    processIsRunning: ProcessRunningChecker = { pid in kill(pid, 0) == 0 },
    launchAgentStateProvider: LaunchAgentStateProvider? = nil,
    reloadLaunchAgents: LaunchAgentReloader? = nil
) async throws -> BridgeRepairReport {
    try ensureRuntimeDirectories(paths)
    let stores = stores ?? RuntimeStores(paths: paths)
    let config = try stores.config.load()
    let source = makeSource?(config) ?? SQLiteMessageSource(dbPath: config.messagesDbPath, trustedSenders: config.effectiveTrustedSenders, databaseMode: config.effectiveMessagesDatabaseMode)
    let lifecycle = ServiceLifecycle(paths: paths)
    let stateProvider = launchAgentStateProvider ?? {
        await (lifecycle.helperLaunchAgentState(), lifecycle.permissionBrokerLaunchAgentState())
    }
    let reloader = reloadLaunchAgents ?? {
        try await lifecycle.startHelperLaunchAgent()
    }

    let originalState = try stores.state.load()
    let staleJob = staleActiveJob(in: originalState, processIsRunning: processIsRunning)
    let missedMessages = try await source.fetchNewMessages(afterRowId: originalState.lastProcessedRowId)
    let replayPlan = buildMissedMessageReplayPlan(
        recoverableBatch: staleJob?.recoverableBatch,
        missedMessages: missedMessages,
        maxMissedRows: options.maxReplay
    )
    let launchStates = await stateProvider()

    var replayStaged = false
    var cursorAdvancedTo: Int64?
    var reloadError: String?
    if !options.dryRun {
        var next = originalState
        if let staleJob {
            // Pre-migration states carry the job in the legacy singular
            // field; migrated states carry it inside its owning thread.
            next.activeJob = nil
            if let jobId = staleJob.jobId, var threads = next.threads,
               let index = threads.firstIndex(where: { $0.activeJob?.jobId == jobId }) {
                threads[index].activeJob = nil
                threads[index].status = ThreadStatus.idle.rawValue
                next.threads = threads
            }
            next.setLastRecoverablePromptBatch(staleJob.recoverableBatch)
        }
        if options.replay {
            if let replayBatch = replayPlan.replayBatch {
                // Staged directly into the keyed set the drain loop reads;
                // nothing folds the legacy singular slot steady-state anymore.
                next.pendingBatches = [replayBatch] + (next.pendingBatches ?? [])
                replayStaged = true
            }
            if replayStaged, let consumed = staleJob?.recoverableBatch,
               let current = next.lastRecoverablePromptBatch,
               recoverableBatchDestinationMatches(current, consumed) {
                // The staged replay already carries the recoverable rows;
                // clear the slot so "try again" can't double-run them.
                next.setLastRecoverablePromptBatch(nil)
            }
        }
        if let last = replayPlan.replayBatch?.items.last ?? missedMessages.last {
            next.lastProcessedRowId = last.rowId
            next.lastProcessedGuid = last.guid
            cursorAdvancedTo = last.rowId
        }
        try stores.state.save(next)
        if options.reloadLaunchAgents {
            do {
                try await reloader()
            } catch {
                reloadError = String(describing: error)
            }
        }
    }

    let report = BridgeRepairReport(
        dryRun: options.dryRun,
        staleJobRecovered: staleJob != nil,
        staleJobThreadId: staleJob?.codexSessionId,
        staleJobTurnId: staleJob?.codexTurnId,
        helperLaunchAgentState: launchStates.0,
        permissionBrokerLaunchAgentState: launchStates.1,
        missedMessageRowIds: missedMessages.map(\.rowId),
        replayRowIds: replayPlan.replayRows,
        replayStaged: replayStaged,
        cursorAdvancedTo: cursorAdvancedTo,
        reloadError: reloadError,
        summary: bridgeRepairSummaryText(
            dryRun: options.dryRun,
            staleJob: staleJob,
            helperState: launchStates.0,
            brokerState: launchStates.1,
            missedRows: missedMessages.map(\.rowId),
            replayRows: replayPlan.replayRows,
            replayStaged: replayStaged,
            cursorAdvancedTo: cursorAdvancedTo,
            reloadError: reloadError
        )
    )
    return report
}

internal func buildMissedMessageReplayPlan(
    recoverableBatch: PendingBatch?,
    missedMessages: [MessageItem],
    maxMissedRows: Int
) -> MissedMessageReplayPlan {
    // Tapback/associated rows are never prompt material; the live pipeline
    // skips them in processIncoming and replay must match.
    let promptMessages = missedMessages.filter { $0.associatedMessageType == nil }
    let boundedMissed = Array(promptMessages.prefix(max(0, maxMissedRows)))
    var seen = Set<String>()
    var replayItems: [MessageItem] = []
    for item in (recoverableBatch?.items ?? []) + boundedMissed {
        guard seen.insert(item.guid).inserted else { continue }
        replayItems.append(item)
    }
    let batch = replayItems.isEmpty ? nil : PendingBatch(
        handleId: replayItems.first?.handleId ?? recoverableBatch?.handleId ?? "",
        service: replayItems.first?.service ?? recoverableBatch?.service ?? "iMessage",
        startedAt: replayItems.first?.receivedAt ?? DateCodec.iso(),
        deadlineAt: "1970-01-01T00:00:00.000Z",
        items: replayItems
    )
    return MissedMessageReplayPlan(
        recoverableRows: recoverableBatch?.items.map(\.rowId) ?? [],
        missedRows: boundedMissed.map(\.rowId),
        replayRows: replayItems.map(\.rowId),
        replayBatch: batch
    )
}

/// Repair can run against a state the helper has not migrated yet, so the
/// legacy singular field is still consulted as a pre-migration fallback.
private func staleActiveJob(in state: BridgeState, processIsRunning: ProcessRunningChecker) -> ActiveJob? {
    for thread in state.runningThreads() {
        guard let job = thread.activeJob, let pid = job.codexPid else { continue }
        if !processIsRunning(pid) { return job }
    }
    guard state.threads == nil, let job = state.activeJob, let pid = job.codexPid else { return nil }
    return processIsRunning(pid) ? nil : job
}

internal func bridgeRepairSummaryText(
    dryRun: Bool,
    staleJob: ActiveJob?,
    helperState: LaunchAgentLoadState,
    brokerState: LaunchAgentLoadState,
    missedRows: [Int64],
    replayRows: [Int64],
    replayStaged: Bool,
    cursorAdvancedTo: Int64?,
    reloadError: String?
) -> String {
    var lines = ["Messages bridge repair\(dryRun ? " dry run" : ""):"]
    if let staleJob {
        lines.append("Stale active job: recovered thread \(staleJob.codexSessionId ?? "none") turn \(staleJob.codexTurnId ?? "none") row \(staleJob.rowId.map(String.init) ?? "none")")
    } else {
        lines.append("Stale active job: none")
    }
    lines.append("Helper LaunchAgent: \(helperState.statusText)")
    lines.append("Permission broker LaunchAgent: \(brokerState.statusText)")
    lines.append("Missed rows: \(missedRows.isEmpty ? "none" : missedRows.map(String.init).joined(separator: ", "))")
    lines.append("Replay rows: \(replayRows.isEmpty ? "none" : replayRows.map(String.init).joined(separator: ", "))")
    if !dryRun {
        lines.append("Replay staged: \(replayStaged ? "yes" : "no")")
        lines.append("Cursor advanced to: \(cursorAdvancedTo.map(String.init) ?? "unchanged")")
        lines.append("LaunchAgent reload: \(reloadError.map { "failed: \($0)" } ?? "requested")")
    }
    return lines.joined(separator: "\n")
}
