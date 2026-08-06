import Foundation

package typealias BridgeDefaultCodexFactory = (_ config: BridgeConfig, _ interactiveCallbackResponder: CodexInteractiveCallbackResponder?) -> any CodexBackend

package struct CriticalStatePersistenceError: Error, CustomStringConvertible, Sendable {
    package let description: String

    package init(_ error: Error) {
        description = "Critical bridge-state persistence failed: \(error)"
    }
}

/// The external transport returned success, but recording that accepted send
/// failed afterward. Callers must surface the persistence failure without
/// retrying or rolling back a pre-send at-most-once watermark.
package struct OutboundPostTransportPersistenceError: Error, CustomStringConvertible, Sendable {
    package let description: String
    package let criticalPersistenceError: CriticalStatePersistenceError?

    package init(_ error: Error) {
        description = "Outbound transport succeeded, but post-send persistence failed: \(error)"
        criticalPersistenceError = error as? CriticalStatePersistenceError
    }
}

private let notesToSelfThreadKey = "notes-to-self"
private let notesToSelfDisplayName = "Notes to Self"

package final class BridgeService: @unchecked Sendable {
    let paths: RuntimePaths
    let stores: RuntimeStores
    let configProvider: any BridgeConfigurationProviding
    private let statePersistence: SerializedStatePersistenceCoordinator
    private let stateMutationLock = NSRecursiveLock()
    private let makeSource: (BridgeConfig) -> MessageSource
    let makeReplySink: (BridgeConfig) -> ReplySink
    let makeCodex: (BridgeConfig) -> any CodexBackend
    let makeDefaultCodex: BridgeDefaultCodexFactory
    // Internal (not private) so the stream-publish seam in
    // BridgeService+StreamPublish.swift can drive the publisher.
    let streamPublisher: StreamPublisherRunner
    let resolveStreamPublisherNPM: StreamPublishNPMResolver
    let useDefaultCodexBackend: Bool
    private let appServerImageConversion: AppServerImageConversion?
    let now: () -> Date
    let metrics: any RuntimeMetricsRecording
    private let tickUptimeNanoseconds: @Sendable () -> UInt64
    private let criticalPersistenceFailureSink: @Sendable (CriticalStatePersistenceError) -> Void
    // Internal (not private) so BridgeService+StreamPublish.swift can claim
    // ledger entries and enqueue publish jobs.
    let stateBox: BridgeStateBox
    private var stopped = false
    let jobQueue = BridgeJobQueue()
    private let activeCodexTasksLock = NSLock()
    private var activeCodexTasks: [String: Task<Void, Never>] = [:]
    private let codexSurfaceCheckLock = NSLock()
    private var codexSurfaceCheckInFlight = false
    /// In-memory rate bound for the out-of-band automation adoption scan
    /// (tick-side; the startup backfill runs unconditionally once).
    private var lastAutomationAdoptionScanAt: Date?
    var state: BridgeState {
        get { stateBox.snapshot() }
        set { stateBox.replace(newValue) }
    }

    package init(
        paths: RuntimePaths = .current(),
        stores: RuntimeStores? = nil,
        configProvider: (any BridgeConfigurationProviding)? = nil,
        makeSource: @escaping (BridgeConfig) -> MessageSource,
        makeReplySink: @escaping (BridgeConfig) -> ReplySink,
        makeCodex: @escaping (BridgeConfig) -> any CodexBackend,
        makeDefaultCodex: BridgeDefaultCodexFactory? = nil,
        streamPublisher: @escaping StreamPublisherRunner = runStreamPublisherProcess,
        resolveStreamPublisherNPM: @escaping StreamPublishNPMResolver = resolveStreamPublisherNPMPath,
        useDefaultCodexBackend: Bool = false,
        appServerImageConversion: AppServerImageConversion? = nil,
        now: @escaping () -> Date = Date.init,
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current,
        tickUptimeNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        statePersistenceWriter: (@Sendable (BridgeState) throws -> Void)? = nil,
        criticalPersistenceFailureSink: @escaping @Sendable (CriticalStatePersistenceError) -> Void = { error in
            FileHandle.standardError.write(Data("ERROR \(error.description)\n".utf8))
        }
    ) {
        let resolvedStores = stores ?? RuntimeStores(paths: paths, metrics: metrics)
        self.paths = paths
        self.stores = resolvedStores
        self.configProvider = configProvider ?? CachedBridgeConfigurationProvider(
            url: paths.configPath,
            defaultValue: { defaultBridgeConfig(paths: paths) }
        )
        if let statePersistenceWriter {
            self.statePersistence = SerializedStatePersistenceCoordinator(metrics: metrics, persist: statePersistenceWriter)
        } else {
            self.statePersistence = SerializedStatePersistenceCoordinator(store: resolvedStores.state, metrics: metrics)
        }
        self.makeSource = makeSource
        self.makeReplySink = makeReplySink
        self.makeCodex = makeCodex
        self.makeDefaultCodex = makeDefaultCodex ?? { config, responder in
            CodexAppServerBackend(config: config, paths: paths, interactiveCallbackResponder: responder)
        }
        self.streamPublisher = streamPublisher
        self.resolveStreamPublisherNPM = resolveStreamPublisherNPM
        self.useDefaultCodexBackend = useDefaultCodexBackend
        self.appServerImageConversion = appServerImageConversion
        self.now = now
        self.metrics = metrics
        self.tickUptimeNanoseconds = tickUptimeNanoseconds
        self.criticalPersistenceFailureSink = criticalPersistenceFailureSink
        self.stateBox = BridgeStateBox(defaultBridgeState())
    }

    package convenience init(
        paths: RuntimePaths = .current(),
        metrics: any RuntimeMetricsRecording = RuntimeMetricsRegistry.current
    ) {
        let databaseRegistry = MessagesDatabaseRegistry()
        self.init(
            paths: paths,
            makeSource: { config in
                let runner = ProcessRunner(metrics: metrics)
                let database = databaseRegistry.database(path: config.messagesDbPath, mode: config.effectiveMessagesDatabaseMode, runner: runner, metrics: metrics)
                return SQLiteMessageSource(dbPath: config.messagesDbPath, trustedSenders: config.effectiveTrustedSenders, database: database)
            },
            makeReplySink: { config in
                let runner = ProcessRunner(metrics: metrics)
                let database = databaseRegistry.database(path: config.messagesDbPath, mode: config.effectiveMessagesDatabaseMode, runner: runner, metrics: metrics)
                return AppleMessagesReplySink(osascriptCommand: config.osascriptCommand, chunkSize: config.chunkSize, messagesDbPath: config.messagesDbPath, runner: runner, database: database, attachmentVerificationTimeoutMs: 8_000, clipboardAttachmentAttempts: 2)
            },
            makeCodex: { CodexAppServerBackend(config: $0, paths: paths) },
            useDefaultCodexBackend: true,
            metrics: metrics
        )
    }

    package func initialize() async throws {
        try ensureRuntimeDirectories(paths)
        var config = try stores.config.ensureExists()
        migrateTrustedSenders(&config)
        try stores.config.save(config)
        if shouldWarnEmptyTrustedSenders(config: config) {
            logBridgeServiceWarning(emptyTrustedSendersWarningText)
        }
        state = try stores.state.load()
        try mutateStateAndSave { state in
            let recipient = config.effectiveTrustedSenders.first ?? config.allowedSender
            state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: recipient, service: "iMessage", now: now())
            // One-time cutover behavior is deliberately conservative: only
            // open conversational records that explicitly snapshot a
            // different cwd are closed. Historical tombstones, pinned
            // automation routes, and legacy records with no saved cwd stay
            // untouched.
            for thread in state.threads ?? [] where thread.closedAt == nil
                && thread.pinned != true
                && thread.cwd != nil
                && thread.cwd != config.codex.cwd {
                state.closeThread(key: thread.key, now: now())
            }
        }
        recoverActiveJobOnStartup()
        writeOwnedArtifactRetentionReport()
        try validateConfig(config)
        backfillExistingAutomationRoutes(config: config)
        maybeStartCodexSurfaceCheck(config: config)
        var cursorState = state
        try await makeSource(config).initializeCursor(state: &cursorState)
        state = cursorState
        try stores.state.save(state)
        state = try stores.state.load()
        try statePersistence.establishBaseline(state)
    }

    private func writeOwnedArtifactRetentionReport() {
        let report = OwnedArtifactRetention(paths: paths).run(
            mode: .reportOnly,
            referencedPaths: ownedArtifactReferencedPaths(state: state),
            now: now()
        )
        guard let data = try? JSONEncoder.pretty.encode(report) else { return }
        try? data.write(to: paths.ownedArtifactRetentionReportPath, options: .atomic)
    }

    package func runForever(
        termination: RuntimeTerminationController = RuntimeTerminationController()
    ) async throws {
        do {
            try await initialize()
            var idleTicks = 0
            var currentIntervalMs = 0
            try await runOrderlyRuntimeLoop(termination: termination) {
                guard !self.stopped else { return nil }
                let didMeaningfulWork = try await tick()
                let config = try configProvider.load()
                idleTicks = didMeaningfulWork ? 0 : idleTicks + 1
                if currentIntervalMs <= 0 {
                    currentIntervalMs = config.pollIntervalMs
                }
                currentIntervalMs = nextPollIntervalMs(
                    currentMs: currentIntervalMs,
                    idleTicks: idleTicks,
                    config: config,
                    hasPendingWork: didMeaningfulWork
                )
                guard !self.stopped else { return nil }
                return UInt64(currentIntervalMs) * 1_000_000
            }
            try statePersistence.flushForCleanShutdown()
        } catch {
            statePersistence.abandonForFailureExit()
            throw error
        }
    }

    package func stop() {
        stopped = true
        cancelAllActiveCodexTasks()
    }

    private func registerActiveCodexTask(jobId: String, task: Task<Void, Never>) {
        activeCodexTasksLock.lock()
        activeCodexTasks[jobId] = task
        activeCodexTasksLock.unlock()
    }

    private func unregisterActiveCodexTask(jobId: String) {
        activeCodexTasksLock.lock()
        activeCodexTasks[jobId] = nil
        activeCodexTasksLock.unlock()
    }

    private func activeCodexTask(forJobId jobId: String) -> Task<Void, Never>? {
        activeCodexTasksLock.lock()
        defer { activeCodexTasksLock.unlock() }
        return activeCodexTasks[jobId]
    }

    private func cancelAllActiveCodexTasks() {
        activeCodexTasksLock.lock()
        let tasks = Array(activeCodexTasks.values)
        activeCodexTasksLock.unlock()
        for task in tasks {
            task.cancel()
        }
    }

    @discardableResult
    package func tick() async throws -> Bool {
        try await measureBridgeRuntimeTick(
            metrics: metrics,
            uptimeNanoseconds: tickUptimeNanoseconds,
            operation: performTick
        )
    }

    private func performTick() async throws -> Bool {
        let config = try configProvider.load()
        try await expireAndRecover(config: config)
        let fetchedMessages = try await processInboundMessages(config: config)
        syncPendingBatch()
        let ranQueuedJobs = try await drainQueue(config: config)
        try await forwardAutomationCompletions(config: config)
        maybeStartCodexSurfaceCheck(config: config)
        try pruneExpiredStreamPublishLedger()
        try saveStateSnapshot(urgency: .noncritical)
        return fetchedMessages || ranQueuedJobs || hasPendingTickWork(stateBox.snapshot())
    }

    private func expireAndRecover(config: BridgeConfig) async throws {
        try mutateStateAndSave { state in
            state.expireIdleThreads(now: now())
        }
        try await expirePendingInteractiveCallbackIfNeeded(config: config)
        try await expirePendingStreamPublishMediaIfNeeded(config: config)
        try await recoverDetachedActiveJobIfNeeded(config: config)
    }

    private func processInboundMessages(config: BridgeConfig) async throws -> Bool {
        let messages = try await makeSource(config).fetchNewMessages(afterRowId: state.lastProcessedRowId)
        for message in messages {
            if isStreamPublishWaitingForMediaText(message.text) {
                try await claimStreamPublishWaitingForMedia(message, config: config)
                continue
            }
            if !message.attachments.isEmpty {
                if shouldDeferForMissingAttachments(message, now: now()) {
                    break
                }
                if try claimAndEnqueuePendingStreamPublishMedia(message) {
                    continue
                }
            }
            if isStreamPublishMessageText(message.text) {
                try claimAndEnqueueStreamPublish(message)
                continue
            }
            if shouldDeferForMissingAttachments(message, now: now()) {
                break
            }
            try await processIncoming(config: config, message: message)
            try recordInboundMediaRefs(message)
        }
        return !messages.isEmpty
    }

    private func forwardAutomationCompletions(config: BridgeConfig) async throws {
        let sink = makeReplySink(config)
        // Reconcile first: adopting out-of-band automations through the
        // state box before the scan means the SAME pass below can already
        // forward their completed runs — no helper restart needed.
        await adoptOutOfBandAutomationsIfDue(config: config, sink: sink)
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: sink,
            now: now(),
            maximumFilesToRead: 50,
            metrics: metrics,
            automationScanMode: config.effectiveAutomationScanMode,
            applyStateMutation: applyAutomationStateMutation,
            sendDelivery: { delivery in
                // Delivery sends anchor to the route's pinned registry thread:
                // tagged like every other thread reply and indexed with kind
                // .automation so inline replies and tapbacks resolve to it.
                try await self.sendReplyRecording(
                    sink,
                    recipient: delivery.route.recipient,
                    service: delivery.route.service,
                    text: self.taggedTextIfThreadKnown(delivery.run.message, threadKey: delivery.threadKey),
                    threadKey: delivery.threadKey,
                    kind: .automation
                )
            }
        )
        do {
            _ = try await warnStaleAutomationRoutesOnce(
                stores: stores,
                staleAfterMs: config.effectiveAutomationStaleAfterMs,
                now: now(),
                applyStateMutation: applyAutomationStateMutation,
                sendWarning: { route, text in
                    try await self.sendReplyRecording(
                        sink,
                        recipient: route.recipient,
                        service: route.service,
                        text: text,
                        threadKey: route.threadKey,
                        kind: .automation
                    )
                }
            )
        } catch let error as CriticalStatePersistenceError {
            throw error
        } catch {
            logBridgeServiceWarning("Stale automation route warning failed: \(error)")
        }
    }

    /// Phase 5 out-of-band adoption: every few minutes (not per tick), scan
    /// `~/.codex/automations` for ACTIVE automations without routes — the
    /// agent creates these via CLI/files during prose orchestration — and
    /// route them to the primary recipient. Silent except an info log plus
    /// ONE announcement text per newly adopted route; the route persists
    /// (through the state box) before the announcement is sent, so a crash
    /// loses the one-liner rather than repeating it.
    private func adoptOutOfBandAutomationsIfDue(config: BridgeConfig, sink: ReplySink) async {
        let nowDate = now()
        if let last = lastAutomationAdoptionScanAt,
           nowDate.timeIntervalSince(last) * 1_000 < Double(codexAutomationAdoptionScanIntervalMs) {
            return
        }
        lastAutomationAdoptionScanAt = nowDate
        guard let recipient = config.effectiveTrustedSenders.first, !recipient.isEmpty else { return }
        let adopted: [CodexAutomationRoute]
        do {
            adopted = try adoptOutOfBandAutomationRoutes(
                automationsDir: paths.codexAutomationsDir,
                stores: stores,
                recipient: recipient,
                now: nowDate,
                applyStateMutation: applyAutomationStateMutation
            )
        } catch {
            reportNonpropagatingOperationError(error)
            return
        }
        for route in adopted {
            logBridgeServiceInfo("Adopted out-of-band automation \(route.automationId) into routes; results will forward to \(route.recipient).")
            do {
                _ = try await sendReplyRecording(
                    sink,
                    recipient: route.recipient,
                    service: route.service,
                    text: adoptedAutomationAnnouncementText(route),
                    kind: .automation
                )
            } catch {
                reportNonpropagatingOperationError(error)
            }
        }
    }

    /// Phase 5 protocol drift alarm: at most once per 24h, run the codex
    /// schema-surface probe fully detached from message flow (like automation
    /// forwarding, but fire-and-forget with a bounded subprocess timeout).
    /// Outcomes fold into `state.codexSurfaceCheck` through the state box;
    /// warning texts stamp their episode signature BEFORE the send so a
    /// crash-after-stamp loses the warning rather than repeating it.
    private func maybeStartCodexSurfaceCheck(config: BridgeConfig) {
        guard codexSurfaceCheckIsDue(state: state.codexSurfaceCheck, now: now()) else { return }
        codexSurfaceCheckLock.lock()
        let alreadyRunning = codexSurfaceCheckInFlight
        if !alreadyRunning { codexSurfaceCheckInFlight = true }
        codexSurfaceCheckLock.unlock()
        guard !alreadyRunning else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { self.clearCodexSurfaceCheckInFlight() }
            let outcome = await runCodexSurfaceCheck(
                codexCommand: config.codex.command,
                tmpDir: self.paths.tmpDir,
                runner: ProcessRunner(metrics: self.metrics),
                metrics: self.metrics
            )
            let decision = codexSurfaceCheckDecision(previous: self.state.codexSurfaceCheck, outcome: outcome, now: self.now())
            guard self.attemptCriticalStateMutation({ state in
                state.codexSurfaceCheck = decision.state
            }) != nil else { return }
            switch outcome {
            case .verified(let tolerated, let version):
                if tolerated.isEmpty {
                    self.logBridgeServiceInfo("Codex surface verified: \(CodexConsumedSurface.requiredMethodCount) required methods present (codex \(version ?? "unknown")).")
                } else {
                    // Soft drift is tolerated: info log + Doctor note only.
                    self.logBridgeServiceInfo("Codex surface verified with tolerated drift: \(tolerated.joined(separator: ", ")) (codex \(version ?? "unknown")).")
                }
            case .missing, .generationFailed:
                self.logBridgeServiceWarning("Codex surface drift: \(decision.state.missingMethods?.joined(separator: ", ") ?? decision.state.lastFailureDetail ?? "unknown")")
            case .generatorUnavailable(let detail, _):
                self.logBridgeServiceInfo("Codex surface check inactive: \(detail)")
            case .transientFailure(let detail):
                self.logBridgeServiceInfo("Codex surface check transient failure: \(detail)")
            }
            guard let warningText = decision.warningText,
                  let recipient = config.effectiveTrustedSenders.first, !recipient.isEmpty else { return }
            let sink = self.makeReplySink(config)
            do {
                _ = try await self.sendReplyRecording(sink, recipient: recipient, service: "iMessage", text: warningText)
            } catch {
                self.reportNonpropagatingOperationError(error)
            }
        }
    }

    private func clearCodexSurfaceCheckInFlight() {
        codexSurfaceCheckLock.lock()
        codexSurfaceCheckInFlight = false
        codexSurfaceCheckLock.unlock()
    }

    /// BridgeStateMutationApplier for automation forwarding: applies the
    /// mutation to the in-memory state box (so the registry thread is visible
    /// to anchor resolution immediately), persists it, and returns the
    /// post-merge disk state so the caller's persisted-watermark check keeps
    /// its original concurrent-save semantics.
    private func applyAutomationStateMutation(_ mutation: (inout BridgeState) -> Void) throws -> BridgeState {
        try mutateStateAndSave { state in
            mutation(&state)
        }
        return try stores.state.load()
    }

    private func pruneExpiredStreamPublishLedger() throws {
        let nowDate = now()
        try mutateStateAndSave { state in
            guard let ledger = state.streamPublishLedger, !ledger.isEmpty else { return }
            let pruned = prunedStreamPublishLedger(ledger, now: nowDate)
            guard pruned.count != ledger.count else { return }
            state.streamPublishLedger = pruned
        }
    }

    private func hasPendingTickWork(_ state: BridgeState) -> Bool {
        if state.pendingBatches?.isEmpty == false { return true }
        if !state.runningThreadKeys().isEmpty { return true }
        if !jobQueue.isEmpty { return true }
        if state.pendingInteractiveCallback?.status == "pending" { return true }
        if let ledger = state.streamPublishLedger,
           ledger.values.contains(where: { !streamPublishStatusIsTerminal($0.status) }) {
            return true
        }
        return false
    }

    private func logBridgeServiceWarning(_ message: String) {
        logBridgeService(level: "WARNING", message)
    }

    private func logBridgeServiceInfo(_ message: String) {
        logBridgeService(level: "INFO", message)
    }

    private func logBridgeService(level: String, _ message: String) {
        let line = "\(DateCodec.iso(now())) \(level) \(message)\n"
        let url = paths.logsDir.appendingPathComponent("swift-helper.log")
        guard let data = line.data(using: .utf8) else { return }
        try? appendRotatingFile(data, to: url)
    }

    private func processIncoming(config: BridgeConfig, message: MessageItem) async throws {
        if let associatedType = message.associatedMessageType {
            try persistInboundCursor(message)
            if TapbackEvent(associatedMessageType: associatedType, emoji: message.associatedMessageEmoji) != nil {
                await handleTapback(message)
            } else {
                logBridgeServiceInfo("Ignoring associated message \(message.guid) with type \(associatedType): not a recognized tapback event.")
            }
            return
        }
        if shouldRouteToPendingInteractiveCallback(message) {
            try persistInboundCursor(message)
            jobQueue.enqueueInteractiveCallbackReply(message)
            return
        }
        if state.runningThreadKeys().isEmpty, message.attachments.isEmpty, isRetryLastPromptText(message.text) {
            try persistInboundCursor(message)
            if try replayLastRecoverableBatchIfRequested(message) { return }
        }
        if let command = localCommandName(message.text), message.attachments.isEmpty {
            try persistInboundCursor(message)
            finalizePendingBatch()
            jobQueue.enqueueLocalCommand(command, message)
            return
        }
        let receiptDate: Date
        if let parsed = DateCodec.parse(message.receivedAt) {
            receiptDate = parsed
        } else {
            receiptDate = now()
            logBridgeServiceWarning("Message \(message.guid) has an invalid receivedAt timestamp; routing it using processing time \(DateCodec.iso(receiptDate)).")
        }
        let slice = bridgeTimeSlice(containing: receiptDate)
        // A slice may use a suffixed registry key if an old non-slice record
        // already occupied the deterministic id. `timeSliceId` remains the
        // identity, while batching/concurrency must use the actual key.
        let sliceThreadKey = (state.threads ?? []).first {
            $0.timeSliceId == slice.id && $0.cwd == config.codex.cwd
        }?.key ?? slice.id
        let openedBatch = try appendAcceptedInboundMessage(
            config: config,
            message: message,
            threadKey: sliceThreadKey,
            messageDate: receiptDate
        )
        if openedBatch, state.runningThreadKeys().contains(sliceThreadKey) {
            await sendSteeringQueuedAck(config: config, message: message, threadKey: sliceThreadKey)
        }
    }

    private func persistInboundCursor(_ message: MessageItem) throws {
        try mutateStateAndSave { state in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
        }
    }

    private func appendAcceptedInboundMessage(
        config: BridgeConfig,
        message: MessageItem,
        threadKey: String?,
        messageDate: Date
    ) throws -> Bool {
        let (finalized, openedBatch) = try mutateStateAndSave { state -> (PendingBatch?, Bool) in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
            let finalized = state.appendPendingBatchMessage(
                message,
                threadKey: threadKey,
                batchWindowMs: config.batchWindowMs,
                messageDate: messageDate
            )
            let opened = state.pendingBatches?
                .first { $0.threadKey == threadKey && $0.handleId == message.handleId && $0.service == message.service }?
                .items.count == 1
            return (finalized, opened)
        }
        if let finalized { jobQueue.enqueuePromptBatch(finalized) }
        return openedBatch
    }

    /// Task 3 steering ack (Phase 2): an anchored text routed to a RUNNING
    /// thread queues behind the current job, so tell the sender immediately.
    /// Callers gate on batch-open (the appended batch's item count hitting 1)
    /// so multi-message batches ack exactly once, and this is a direct send —
    /// not the throttled progress-update path — so the ack is throttle-exempt.
    private func sendSteeringQueuedAck(config: BridgeConfig, message: MessageItem, threadKey: String) async {
        do {
            _ = try await sendReplyRecording(
                makeReplySink(config), recipient: message.handleId, service: message.service,
                text: taggedText(steeringQueuedAckText, threadKey: threadKey), threadKey: threadKey, kind: .progress
            )
        } catch {
            reportNonpropagatingOperationError(error)
        }
    }

    /// Phase 1 routing: inline-reply anchor or nothing.
    private func resolveAnchoredThreadKey(_ message: MessageItem) -> String? {
        guard let originator = message.threadOriginatorGuid,
              let key = state.threadKey(forSentGuid: originator),
              let thread = state.thread(forKey: key),
              thread.closedAt == nil else { return nil }
        return key
    }

    /// Resolves a tapback's exact target through the sent-message index.
    /// Existing callback/cancel/status gestures retain their bridge-control
    /// meanings; every other add/remove event becomes conversational input
    /// for the owning Codex task.
    package func handleTapback(_ message: MessageItem) async {
        guard let event = TapbackEvent(associatedMessageType: message.associatedMessageType, emoji: message.associatedMessageEmoji) else {
            logBridgeServiceInfo("Ignoring associated message \(message.guid) with type \(message.associatedMessageType?.description ?? "none"): not a tapback event.")
            return
        }
        guard let targetGuid = normalizedAssociatedMessageGuid(message.associatedMessageGuid) else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): it carries no associated message guid.")
            return
        }
        guard let ref = state.sentMessageIndex?.last(where: { $0.guid == targetGuid }) else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): target \(targetGuid) is not an indexed bridge-sent message (aged out or not bridge-sent).")
            return
        }
        guard let thread = state.thread(forKey: ref.threadKey), thread.closedAt == nil else {
            logBridgeServiceInfo("Ignoring \(event.reaction) tapback \(message.guid): thread \(ref.threadKey) is closed.")
            return
        }
        if event.action == .removed {
            await queueConversationalTapback(event, message: message, targetGuid: targetGuid, threadKey: thread.key)
            return
        }
        switch (event.kind, ref.messageKind) {
        case (.liked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "yes")
        case (.disliked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "no")
        case (.disliked, .some(.reply)), (.disliked, .some(.progress)):
            await steerThreadForDislike(fromTapback: message, threadKey: thread.key)
        case (.questioned, _):
            await sendThreadStatus(forTapback: message, threadKey: thread.key)
        default:
            await queueConversationalTapback(event, message: message, targetGuid: targetGuid, threadKey: thread.key)
        }
    }

    private func queueConversationalTapback(_ event: TapbackEvent, message: MessageItem, targetGuid: String, threadKey: String) async {
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping tapback \(message.guid): could not load config (\(error)).")
            return
        }
        var synthetic = message
        synthetic.text = "The user \(event.action.rawValue) the \(event.reaction) reaction to one of your messages (target message GUID: \(targetGuid)). Treat this reaction as a first-class conversational message. Infer its meaning from the conversation and respond only if a reply is useful."
        synthetic.attachments = []
        appendToPendingBatch(config: config, message: synthetic, threadKey: threadKey)
    }

    /// 👍/👎 on a still-pending question answers the callback with a
    /// synthesized yes/no through the normal reply path, so the blocking
    /// waiter, job bookkeeping, and tagged confirmation all behave exactly
    /// as if the user had texted the word. Binding is message-level: when
    /// the callback recorded its question send's guid, the tapback must be
    /// anchored to that exact message — a 👍 on an OLDER question can never
    /// answer a newer callback. A nil questionGuid (legacy state, or a sink
    /// without delivery guids) keeps the thread-level behavior.
    private func answerPendingCallback(fromTapback message: MessageItem, thread: BridgeThread, anchorGuid: String, answer: String) async {
        guard let callback = state.pendingInteractiveCallback,
              callback.status == "pending",
              let jobId = thread.activeJob?.jobId,
              callback.jobId == jobId else {
            logBridgeServiceInfo("Ignoring tapback answer \"\(answer)\" for thread \(thread.key): no pending interactive callback belongs to that thread's job.")
            return
        }
        guard callback.questionGuid == nil || callback.questionGuid == anchorGuid else {
            logBridgeServiceInfo("Ignoring tapback answer \"\(answer)\" for thread \(thread.key): the tapback anchors to \(anchorGuid), not the pending callback's question \(callback.questionGuid ?? "?").")
            return
        }
        var synthetic = message
        synthetic.text = answer
        synthetic.attachments = []
        do {
            try await handleInteractiveCallbackReply(synthetic)
        } catch {
            logBridgeServiceWarning("Tapback answer \"\(answer)\" for thread \(thread.key) failed: \(error)")
        }
    }

    /// 👎 on a reply/progress message: cancel the thread's running job, or
    /// queue a rethink follow-up turn when the thread is idle and live.
    private func steerThreadForDislike(fromTapback message: MessageItem, threadKey: String) async {
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping dislike tapback \(message.guid): could not load config (\(error)).")
            return
        }
        if state.runningThreadKeys().contains(threadKey) {
            let text = cancelJob(threadKey: threadKey)
            do {
                _ = try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: text, threadKey: threadKey, kind: .reply)
            } catch {
                reportNonpropagatingOperationError(error)
            }
            return
        }
        guard let thread = state.thread(forKey: threadKey), thread.isLive(now: now()), thread.threadStatus == .idle else {
            logBridgeServiceInfo("No dislike action for thread \(threadKey): it is neither running nor idle and live (vocabulary v1); ignoring.")
            return
        }
        // Dedup: a second 👎 while the rethink is still queued would just
        // double the same prompt in the next turn; skip it.
        let rethinkAlreadyQueued = state.pendingBatches?.contains { batch in
            batch.threadKey == threadKey && batch.items.contains { $0.text == tapbackRethinkPromptText }
        } ?? false
        if rethinkAlreadyQueued {
            logBridgeServiceInfo("Skipping rethink for thread \(threadKey): a pending batch already carries the rethink prompt.")
            return
        }
        var synthetic = message
        synthetic.text = tapbackRethinkPromptText
        synthetic.attachments = []
        appendToPendingBatch(config: config, message: synthetic, threadKey: threadKey)
    }

    /// ❓ on any bridge message: reply immediately (bridge-side, no Codex
    /// call) with a plain-words status of the target thread.
    private func sendThreadStatus(forTapback message: MessageItem, threadKey: String) async {
        guard let thread = state.thread(forKey: threadKey) else { return }
        let config: BridgeConfig
        do {
            config = try configProvider.load()
        } catch {
            logBridgeServiceWarning("Dropping question tapback \(message.guid): could not load config (\(error)).")
            return
        }
        do {
            _ = try await sendReplyRecording(
                makeReplySink(config), recipient: message.handleId, service: message.service,
                text: tapbackThreadStatusText(thread), threadKey: threadKey, kind: .progress
            )
        } catch {
            reportNonpropagatingOperationError(error)
        }
    }

    /// The status body always opens with the 【name】 tag (regardless of live
    /// thread count, since the answer is about one specific thread), so it is
    /// not additionally wrapped in taggedText.
    private func tapbackThreadStatusText(_ thread: BridgeThread) -> String {
        var lines = ["【\(thread.displayName)】 is \(plainWordsThreadStatus(thread.threadStatus))."]
        if let job = thread.activeJob {
            lines.append("Working on: \(job.promptPreview)")
            if let summary = job.lastObservedSummary, !summary.isEmpty {
                lines.append("Latest: \(summary)")
            }
        } else {
            if let summary = thread.summary, !summary.isEmpty {
                lines.append("Summary: \(summary)")
            }
            lines.append("Last activity: \(plainWordsRelativeAge(of: thread.lastActivityAt))")
        }
        return lines.joined(separator: "\n")
    }

    /// Plain-words age against the injected clock; the shared formatter
    /// lives in TextUtils so automation staleness text can reuse it.
    func plainWordsRelativeAge(of stamp: String) -> String {
        BridgeCore.plainWordsRelativeAge(of: stamp, now: now())
    }

    private func plainWordsThreadStatus(_ status: ThreadStatus) -> String {
        switch status {
        case .idle:
            return "idle"
        case .running:
            return "running"
        case .waitingForUser:
            return "waiting for your reply"
        case .failed:
            return "failed"
        }
    }

    private func replayLastRecoverableBatchIfRequested(_ message: MessageItem) throws -> Bool {
        guard message.attachments.isEmpty, isRetryLastPromptText(message.text) else { return false }
        let anchorKey = resolveAnchoredThreadKey(message)
        let batch = try mutateStateAndSave { state -> PendingBatch? in
            state.takeLastRecoverablePromptBatch(for: message, anchorKey: anchorKey)
        }
        guard let batch else { return false }
        jobQueue.enqueuePromptBatch(batch)
        return true
    }

    private func shouldDeferForMissingAttachments(_ message: MessageItem, now: Date) -> Bool {
        shouldDeferMessageForMissingAttachments(message, now: now)
    }

    /// Returns true when the append opened a fresh batch for the message's
    /// destination (its item count is 1 after the mutation) — the once-per-
    /// batch-open signal the steering ack keys on.
    @discardableResult
    private func appendToPendingBatch(config: BridgeConfig, message: MessageItem, threadKey: String?, messageDate: Date? = nil) -> Bool {
        let messageDate = messageDate ?? DateCodec.parse(message.receivedAt) ?? now()
        let (finalized, openedBatch) = stateBox.mutate { state -> (PendingBatch?, Bool) in
            let finalized = state.appendPendingBatchMessage(message, threadKey: threadKey, batchWindowMs: config.batchWindowMs, messageDate: messageDate)
            let opened = state.pendingBatches?
                .first { $0.threadKey == threadKey && $0.handleId == message.handleId && $0.service == message.service }?
                .items.count == 1
            return (finalized, opened)
        }
        if let finalized {
            jobQueue.enqueuePromptBatch(finalized)
        }
        return openedBatch
    }

    @discardableResult
    private func finalizePendingBatch() -> [PendingBatch] {
        let batches = stateBox.mutate { state in
            state.finalizeAllPendingBatches()
        }
        for batch in batches { jobQueue.enqueuePromptBatch(batch) }
        return batches
    }

    private func syncPendingBatch() {
        let expired = stateBox.mutate { state in
            state.finalizeExpiredPendingBatches(now: now())
        }
        for batch in expired { jobQueue.enqueuePromptBatch(batch) }
    }

    @discardableResult
    private func drainQueue(config: BridgeConfig) async throws -> Bool {
        var ranQueuedJob = false
        let cap = BridgeConstants.maxConcurrentThreads
        while true {
            let snapshot = state
            let running = snapshot.runningThreadKeys()
            let job = jobQueue.dequeueNext { job in
                switch job {
                case .localCommand, .interactiveCallbackReply:
                    return false
                case .streamPublish:
                    return !running.isEmpty
                case .promptBatch(let batch):
                    if running.count >= cap { return true }
                    let key = canonicalDestinationThreadKey(for: batch, state: snapshot, config: config)
                    if running.contains(key) { return true }
                    return false
                }
            }
            guard let job else { break }
            ranQueuedJob = true
            switch job {
            case .localCommand(let command, let message):
                try await handleLocalCommand(command, message: message)
            case .interactiveCallbackReply(let message):
                try await handleInteractiveCallbackReply(message)
            case .streamPublish(let message):
                try await handleStreamPublish(message)
            case .promptBatch(let batch):
                try await startPromptBatch(batch)
            }
        }
        return ranQueuedJob
    }

    /// Maps a pre-creation batch key to the actual registry key chosen for its
    /// slice. This matters only when a legacy record already occupied the
    /// deterministic id and the slice had to use a suffixed key: all batches
    /// queued in the same poll must still share one concurrency destination.
    private func canonicalDestinationThreadKey(for batch: PendingBatch, state: BridgeState, config: BridgeConfig) -> String {
        if isNotesToSelfBatch(batch) {
            return notesToSelfThreadKey
        }
        let receiptDate = batch.items.first.flatMap { DateCodec.parse($0.receivedAt) }
            ?? DateCodec.parse(batch.startedAt)
            ?? now()
        let slice = bridgeTimeSlice(containing: receiptDate)
        if let key = batch.threadKey,
           let explicit = state.thread(forKey: key),
           explicit.timeSliceId == nil,
           key != slice.id {
            return explicit.key
        }
        return (state.threads ?? []).first {
            $0.timeSliceId == slice.id && $0.cwd == config.codex.cwd
        }?.key ?? batch.threadKey ?? slice.id
    }

    /// Public for tests (mirrors the sendReplyRecording precedent): decides
    /// whether an inbound message is consumed as the pending callback's answer.
    package func shouldRouteToPendingInteractiveCallback(_ message: MessageItem) -> Bool {
        guard let callback = state.pendingInteractiveCallback,
              callback.status == "pending",
              callback.recipient == message.handleId,
              callback.service == message.service else {
            return false
        }
        if message.attachments.isEmpty, localCommandName(message.text) != nil {
            return false
        }
        // Anchor-aware routing: an inline reply anchored to a DIFFERENT thread
        // than the callback's owning job routes normally instead of being
        // consumed as the callback answer. When the callback's job or its
        // owning thread can't be resolved, fall back to routing-to-callback.
        if let anchoredKey = resolveAnchoredThreadKey(message),
           let callbackJobId = callback.jobId,
           let owningKey = state.threads?.first(where: { $0.activeJob?.jobId == callbackJobId })?.key,
           anchoredKey != owningKey {
            return false
        }
        return true
    }

    private func handleInteractiveCallbackReply(_ message: MessageItem) async throws {
        guard let callback = stateBox.mutate({ state in
            state.markPendingInteractiveCallbackAnswered(message: message, answeredAt: DateCodec.iso(now()))
        }) else { return }
        var owningKey: String?
        if let jobId = callback.jobId {
            owningKey = owningThreadKey(forJobId: jobId)
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.waitingForUser)
                job.lastObservedSummary = "Captured a Messages reply for pending app-server callback \(callback.callbackId)."
                job.lastEventAt = DateCodec.iso(now())
            }
            // The captured answer unblocks the turn, so the thread resumes
            // running while the job finishes the callback round-trip.
            setThreadStatus(.running, threadKey: owningKey)
        }
        try saveStateSnapshot()
        let config = try configProvider.load()
        if callback.method == bridgeSmokeCallbackMethod {
            try mutateStateAndSave { state in
                state.clearPendingInteractiveCallback()
            }
            let marker = callback.jsonRpcId ?? callback.callbackId
            try await sendReplyRecording(
                makeReplySink(config),
                recipient: message.handleId,
                service: message.service,
                text: """
                Smoke callback passed: \(marker)
                Reply row: \(message.rowId)
                Reply guid: \(message.guid)
                Captured: \(message.text)
                """
            )
            return
        }
        try await sendReplyRecording(
            makeReplySink(config),
            recipient: message.handleId,
            service: message.service,
            text: taggedTextIfThreadKnown("Got it. I captured that reply for the pending Codex prompt.", threadKey: owningKey),
            threadKey: owningKey,
            kind: .reply
        )
    }

    private func expirePendingInteractiveCallbackIfNeeded(config: BridgeConfig) async throws {
        guard let callback = stateBox.mutate({ state in
            state.markPendingInteractiveCallbackExpired(now: now())
        }) else {
            return
        }
        let owningKey = callback.jobId.flatMap { owningThreadKey(forJobId: $0) }
        if let jobId = callback.jobId {
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.failed)
                job.lastObservedSummary = callback.failureText
                job.lastEventAt = DateCodec.iso(now())
            }
        }
        try saveStateSnapshot()
        // Indexed as progress, not question: a timeout NOTICE must never be
        // able to bind a tapback answer to a later callback.
        try await sendReplyRecording(
            makeReplySink(config),
            recipient: callback.recipient,
            service: callback.service,
            text: taggedTextIfThreadKnown("The pending Codex prompt timed out waiting for your reply.", threadKey: owningKey),
            threadKey: owningKey,
            kind: .progress
        )
        try mutateStateAndSave { state in
            state.clearPendingInteractiveCallback()
        }
    }

    private func interactiveCallbackResponder(jobId: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig) -> CodexInteractiveCallbackResponder {
        { [weak self] method, requestId, params in
            guard let self else {
                return interactiveCallbackCancelResponse(method: method, answer: nil, params: params)
            }
            return try self.handleAppServerInteractiveCallback(
                method: method,
                requestId: requestId,
                params: params,
                jobId: jobId,
                replySink: replySink,
                recipient: recipient,
                service: service,
                config: config
            )
        }
    }

    private func handleAppServerInteractiveCallback(method: String, requestId: Any, params: [String: Any]?, jobId: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig) throws -> [String: Any] {
        let callbackId = UUID().uuidString
        let startedAt = now()
        let waitMs = max(1_000, config.timeoutMs - 1_000)
        let deadline = startedAt.addingTimeInterval(Double(waitMs) / 1_000)
        let callback = PendingInteractiveCallback(
            callbackId: callbackId,
            jobId: jobId,
            jsonRpcId: String(describing: requestId),
            method: method,
            recipient: recipient,
            service: service,
            prompt: interactiveCallbackPrompt(method: method, params: params),
            createdAt: DateCodec.iso(startedAt),
            expiresAt: DateCodec.iso(deadline),
            status: "pending"
        )
        // Single-slot callback under concurrency: never overwrite a different
        // job's pending callback — decline this request instead, leaving the
        // waiting job's callback untouched.
        let claimed = try mutateStateAndSave { state in
            state.claimPendingInteractiveCallbackSlot(callback)
        }
        guard claimed else {
            logBridgeServiceWarning("Declined interactive callback \(method) for job \(jobId): \(interactiveCallbackBusyDeclineReason)")
            return interactiveCallbackBusyResponse()
        }
        let owningKey = owningThreadKey(forJobId: jobId)
        updateActiveJob(jobId: jobId) { job in
            job.setStatus(.waitingForUser)
            job.lastObservedSummary = "Codex is waiting for a Messages reply to continue."
            job.lastEventAt = DateCodec.iso(startedAt)
        }
        setThreadStatus(.waitingForUser, threadKey: owningKey)
        let questionText = """
        Codex needs your input to continue:
        \(callback.prompt)

        Reply here with your answer, or send /cancel.
        """
        let questionGuid = try runAsyncBlocking {
            try await self.sendReplyRecording(
                replySink,
                recipient: recipient,
                service: service,
                text: self.taggedTextIfThreadKnown(questionText, threadKey: owningKey),
                threadKey: owningKey,
                kind: .question
            )
        }
        // Message-level answer binding: remember which send asked this
        // callback's question so only a tapback anchored to that exact
        // message can answer it.
        if let questionGuid {
            try mutateStateAndSave { state in
                state.setPendingInteractiveCallbackQuestionGuid(callbackId: callbackId, questionGuid: questionGuid)
            }
        }
        guard let answer = try waitForInteractiveCallbackAnswer(callbackId: callbackId, until: deadline) else {
            try markInteractiveCallbackFinished(callbackId: callbackId, status: "timedOut", failureText: "Timed out waiting for a Messages reply.")
            // The turn continues with a cancel response, so the thread goes
            // back to running rather than staying parked on waitingForUser.
            setThreadStatus(.running, threadKey: owningKey)
            // Indexed as progress, not question: a timeout NOTICE must never
            // be able to bind a tapback answer to a later callback.
            _ = try runAsyncBlocking {
                try await self.sendReplyRecording(
                    replySink,
                    recipient: recipient,
                    service: service,
                    text: self.taggedTextIfThreadKnown("The pending Codex prompt timed out waiting for your reply.", threadKey: owningKey),
                    threadKey: owningKey,
                    kind: .progress
                )
            }
            return interactiveCallbackCancelResponse(method: method, answer: nil, params: params)
        }
        try markInteractiveCallbackFinished(callbackId: callbackId, status: "completed", failureText: nil)
        return interactiveCallbackSuccessResponse(method: method, answer: answer, params: params)
    }

    private func waitForInteractiveCallbackAnswer(callbackId: String, until deadline: Date) throws -> String? {
        // Answers and expirations land in stateBox first (handleInteractiveCallbackReply,
        // expirePendingInteractiveCallbackIfNeeded), so the in-memory snapshot is
        // authoritative here — no need to re-read and decode the state file each tick.
        while Date() < deadline {
            let latest = stateBox.snapshot().pendingInteractiveCallback
            if latest?.callbackId != callbackId {
                return nil
            }
            switch latest?.status {
            case "answered":
                return latest?.responseText ?? ""
            case "canceled", "cancelled", "timedOut", "timeout", "failed":
                return nil
            default:
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        return nil
    }

    private func markInteractiveCallbackFinished(callbackId: String, status: String, failureText: String?) throws {
        let didFinish = try mutateStateAndSave { state -> Bool in
            state.markPendingInteractiveCallbackFinished(
                callbackId: callbackId,
                status: status,
                failureText: failureText
            ) != nil
        }
        if didFinish {
            try mutateStateAndSave { state in
                state.clearPendingInteractiveCallback()
            }
        }
    }

    private func handleLocalCommand(_ command: String, message: MessageItem) async throws {
        let config = try configProvider.load()
        if command == "/codex", message.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "/codex retry-last-send" {
            let text = try await retryLastOutboundSend(config: config)
            _ = try await makeReplySink(config).sendReply(recipient: message.handleId, service: message.service, text: text)
            try saveStateSnapshot()
            return
        }
        if command == "/codex", isCodexSmokeCommand(message.text) {
            try await runCodexSmokeCommand(message.text, message: message, config: config)
            try saveStateSnapshot()
            return
        }
        let anchorKey = resolveAnchoredThreadKey(message)
        let text = command == "/codex"
            ? try await runCodexCommand(message.text, config: config, recipient: message.handleId, service: message.service, anchorKey: anchorKey)
            : runLocalCommand(message.text, anchorKey: anchorKey)
        try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: text)
        try saveStateSnapshot()
    }

    func saveStateSnapshot(urgency: StateSaveUrgency = .critical) throws {
        stateMutationLock.lock()
        defer { stateMutationLock.unlock() }
        do {
            try statePersistence.save(stateBox.snapshot(), urgency: urgency)
        } catch {
            throw CriticalStatePersistenceError(error)
        }
    }

    @discardableResult
    func mutateStateAndSave<T>(_ update: (inout BridgeState) throws -> T) throws -> T {
        stateMutationLock.lock()
        defer { stateMutationLock.unlock() }
        var candidate = stateBox.snapshot()
        let result = try update(&candidate)
        do {
            try statePersistence.save(candidate, urgency: .critical)
        } catch {
            throw CriticalStatePersistenceError(error)
        }
        stateBox.replace(candidate)
        return result
    }

    @discardableResult
    func attemptCriticalStateMutation<T>(_ update: (inout BridgeState) throws -> T) -> T? {
        do {
            return try mutateStateAndSave(update)
        } catch let error as CriticalStatePersistenceError {
            reportCriticalPersistenceFailure(error)
            return nil
        } catch {
            logBridgeServiceWarning("Critical state mutation failed before persistence: \(error)")
            return nil
        }
    }

    func reportCriticalPersistenceFailure(_ error: CriticalStatePersistenceError) {
        stopped = true
        cancelAllActiveCodexTasks()
        statePersistence.abandonForFailureExit()
        criticalPersistenceFailureSink(error)
    }

    func reportNonpropagatingOperationError(_ error: Error) {
        if let postTransport = error as? OutboundPostTransportPersistenceError,
           let critical = postTransport.criticalPersistenceError {
            reportCriticalPersistenceFailure(critical)
        } else if let critical = error as? CriticalStatePersistenceError {
            reportCriticalPersistenceFailure(critical)
        } else {
            logBridgeServiceWarning("Background bridge operation failed: \(error)")
        }
    }

    func startPromptBatch(_ batch: PendingBatch) async throws {
        let batch = batch
        let config = try configProvider.load()
        let replySink = makeReplySink(config)
        try await recoverPreviousImageReferenceIfNeeded(for: batch)
        if shouldAskForMissingSourceImage(batch) {
            try await sendReplyRecording(
                replySink,
                recipient: batch.handleId,
                service: batch.service,
                text: "Please send the image you want me to modify, then tell me the edit you want."
            )
            return
        }
        let jobStartedAt = now()
        let jobId = UUID().uuidString
        let threadKey = try mutateStateAndSave { state -> String in
            resolveOrCreateThread(for: batch, state: &state, config: config, now: jobStartedAt)
        }
        // Stamp the resolved key onto the recoverable copy: an unanchored
        // batch arrives with threadKey nil, and an unkeyed recoverable slot
        // would collide with other destinations and replay into a fresh
        // thread instead of the one that failed.
        var recoverableBatch = batch
        recoverableBatch.threadKey = threadKey
        let activeJob = ActiveJob(
            jobId: jobId,
            guid: batch.items.last?.guid,
            rowId: batch.items.last?.rowId,
            type: "promptBatch",
            receivedAt: DateCodec.iso(jobStartedAt),
            promptPreview: buildBatchPreview(batch),
            recipient: batch.handleId,
            service: batch.service,
            startedAt: DateCodec.iso(jobStartedAt),
            lastProgressAt: nil,
            lastUserUpdateAt: nil,
            lastEventAt: nil,
            codexPid: nil,
            codexSessionId: nil,
            codexTurnId: nil,
            outputPath: nil,
            sessionLogPath: nil,
            status: ActiveJobStatus.starting.rawValue,
            lastObservedSummary: "Starting.",
            permissionRecoveryAttempts: 0,
            waitingForPermissionSince: nil,
            lastPermissionEventId: nil,
            recoverableBatch: recoverableBatch,
            threadKey: threadKey
        )
        var request = try mutateStateAndSave { state -> PromptRequest in
            var request = buildPromptRequest(from: batch, recentMediaRefs: state.recentMediaRefs ?? [])
            _ = state.updateThread(key: threadKey, now: jobStartedAt) { thread in
                thread.activeJob = activeJob
                thread.status = ThreadStatus.running.rawValue
                if thread.timeSliceId != nil {
                    request.threadName = thread.displayName
                    request.threadNamePolicy = .enforce
                }
            }
            if threadKey == notesToSelfThreadKey {
                request.promptText = """
                Store this note durably in this thread. Do not analyze, expand, categorize, or act on it. Reply with exactly: Noted.

                \(request.promptText)
                """
            }
            // Live diagnostics: /codex status renders these codexSession
            // timestamps (the session id/expiry now come from the registry).
            var session = state.codexSession
            session.lastPromptAt = DateCodec.iso(jobStartedAt)
            state.codexSession = session
            return request
        }
        // Long-task detection and timeout shaping key off the user's own
        // words, so both run before the bridge-context digest is prepended.
        let longTask = usesLongTaskTimeout(request.promptText)

        let effectiveConfig = configForPrompt(config, request: request)
        // Bridge-context digest: prepended exactly once per prompt, after
        // the thread registry mutation above so the digest sees this batch's
        // own (primary) thread too.
        request.promptText = promptTextWithBridgeContext(
            digest: bridgeContextDigest(state: state, staleAfterMs: config.effectiveAutomationStaleAfterMs, now: jobStartedAt),
            promptText: request.promptText
        )

        if longTask, effectiveConfig.effectiveActiveJobAckEnabled {
            do {
                _ = try await sendReplyRecording(
                    replySink, recipient: batch.handleId, service: batch.service,
                    text: taggedText(effectiveConfig.effectiveActiveJobAckText, threadKey: threadKey),
                    threadKey: threadKey, kind: .progress
                )
            } catch {
                reportNonpropagatingOperationError(error)
            }
            updateActiveJob(jobId: jobId) { job in
                job.lastUserUpdateAt = DateCodec.iso(now())
            }
        }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.runActiveCodexJob(jobId: jobId, threadKey: threadKey, config: effectiveConfig, request: request, batch: batch)
        }
        registerActiveCodexTask(jobId: jobId, task: task)
    }

    /// Reuses the exact receipt-time slice, including a closed historical
    /// slice reactivated for delayed delivery; otherwise creates it lazily.
    /// Explicit existing keys survive only for anchor-aware control/retry
    /// traffic, never for ordinary conversational prompts.
    private func resolveOrCreateThread(for batch: PendingBatch, state: inout BridgeState, config: BridgeConfig, now nowDate: Date) -> String {
        if isNotesToSelfBatch(batch) {
            if state.thread(forKey: notesToSelfThreadKey) != nil {
                _ = state.updateThread(key: notesToSelfThreadKey, now: nowDate) { thread in
                    thread.displayName = notesToSelfDisplayName
                    thread.recipient = batch.handleId
                    thread.service = batch.service
                    thread.cwd = config.codex.cwd
                    thread.timeSliceId = nil
                    thread.expiresAt = nil
                    thread.pinned = true
                    thread.closedAt = nil
                    thread.status = ThreadStatus.idle.rawValue
                }
                return notesToSelfThreadKey
            }
            state.upsertThread(BridgeThread(
                key: notesToSelfThreadKey,
                displayName: notesToSelfDisplayName,
                recipient: batch.handleId,
                service: batch.service,
                cwd: config.codex.cwd,
                summary: buildBatchPreview(batch),
                createdAt: DateCodec.iso(nowDate),
                lastActivityAt: DateCodec.iso(nowDate),
                pinned: true
            ))
            return notesToSelfThreadKey
        }
        let receiptDate = batch.items.first.flatMap { DateCodec.parse($0.receivedAt) }
            ?? DateCodec.parse(batch.startedAt)
            ?? nowDate
        let slice = bridgeTimeSlice(containing: receiptDate)
        if let key = batch.threadKey,
           let existing = state.thread(forKey: key),
           existing.timeSliceId == nil,
           key != slice.id,
           existing.closedAt == nil {
            return existing.key
        }

        if let existing = (state.threads ?? []).first(where: {
            $0.timeSliceId == slice.id && $0.cwd == config.codex.cwd
        }) {
            _ = state.updateThread(key: existing.key, now: nowDate) { thread in
                thread.closedAt = nil
                thread.status = ThreadStatus.idle.rawValue
                thread.displayName = slice.title
                thread.expiresAt = DateCodec.iso(slice.endsAt)
            }
            return existing.key
        }

        let existingKeys = (state.threads ?? []).map(\.key)
        let key = existingKeys.contains(slice.id)
            ? threadKeySlug(from: slice.id, existingKeys: existingKeys)
            : slice.id
        let thread = BridgeThread(
            key: key,
            displayName: slice.title,
            recipient: batch.handleId,
            service: batch.service,
            cwd: config.codex.cwd,
            timeSliceId: slice.id,
            summary: buildBatchPreview(batch),
            createdAt: DateCodec.iso(nowDate),
            lastActivityAt: DateCodec.iso(nowDate),
            expiresAt: DateCodec.iso(slice.endsAt)
        )
        state.upsertThread(thread)
        return key
    }

    /// Prefixes outbound text with the thread's display name. Pinned
    /// automation threads are ALWAYS tagged (provenance: the user should know
    /// a text came from 【morning-digest】). Conversational sends are tagged
    /// only while more than one non-pinned thread is live — a pinned
    /// automation thread never expires, so counting it would keep ordinary
    /// single-conversation chat tagged forever.
    private func taggedText(_ text: String, threadKey: String) -> String {
        guard let thread = state.thread(forKey: threadKey) else { return text }
        if thread.pinned == true {
            return "【\(thread.displayName)】 \(text)"
        }
        let conversational = state.liveThreads(now: now()).filter { $0.pinned != true }
        guard conversational.count > 1 else { return text }
        return "【\(thread.displayName)】 \(text)"
    }

    /// taggedText for callers that resolved a thread key best-effort (for
    /// example from a job id): a nil key sends the text untouched.
    private func taggedTextIfThreadKnown(_ text: String, threadKey: String?) -> String {
        guard let threadKey else { return text }
        return taggedText(text, threadKey: threadKey)
    }

    private func owningThreadKey(forJobId jobId: String) -> String? {
        stateBox.snapshot().threads?.first { $0.activeJob?.jobId == jobId }?.key
    }

    private func setThreadStatus(_ status: ThreadStatus, threadKey: String?) {
        guard let threadKey else { return }
        attemptCriticalStateMutation { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.status = status.rawValue
            }
        }
    }

    /// Startup successor to the single morning-digest backfill (Phase 5):
    /// silently adopt every ACTIVE on-disk automation that has no route yet,
    /// so pre-existing automations are routed without any announcement noise.
    private func backfillExistingAutomationRoutes(config: BridgeConfig) {
        guard let recipient = config.effectiveTrustedSenders.first, !recipient.isEmpty else { return }
        let adopted: [CodexAutomationRoute]
        do {
            adopted = try adoptOutOfBandAutomationRoutes(
                automationsDir: paths.codexAutomationsDir,
                stores: stores,
                recipient: recipient,
                now: now(),
                applyStateMutation: applyAutomationStateMutation
            )
        } catch {
            reportNonpropagatingOperationError(error)
            return
        }
        for route in adopted {
            logBridgeServiceInfo("Adopted existing automation \(route.automationId) into routes at startup.")
        }
    }

    private func runActiveCodexJob(jobId: String, threadKey: String, config: BridgeConfig, request: PromptRequest, batch: PendingBatch) async {
        // Idempotent with clearActiveJob's unregister; guarantees the task
        // registry entry never leaks on any early-return path.
        defer { unregisterActiveCodexTask(jobId: jobId) }
        let replySink = makeReplySink(config)
        do {
            let response = try await invokeCodexWithRecovery(config: config, request: request, jobId: jobId, threadKey: threadKey, replySink: replySink, recipient: batch.handleId, service: batch.service)
            if threadKey == notesToSelfThreadKey {
                try await sendReplyRecording(
                    replySink,
                    recipient: batch.handleId,
                    service: batch.service,
                    text: "Noted.",
                    threadKey: threadKey
                )
            } else {
                try await sendOutgoingReply(response, replySink: replySink, recipient: batch.handleId, service: batch.service, config: config, request: request, threadKey: threadKey)
            }
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: response, jobId: jobId)
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.completed)
                job.lastObservedSummary = "Completed."
            }
            attemptCriticalStateMutation { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.status = ThreadStatus.idle.rawValue
                    // Bridge-side summary for the dispatcher digest: the
                    // completed batch's preview, refreshed without any extra
                    // model call.
                    thread.summary = buildBatchPreview(batch)
                }
                var session = state.codexSession
                session.lastCompletedAt = DateCodec.iso(now())
                session.lastErrorAt = nil
                state.codexSession = session
            }
        } catch let error as OutboundPostTransportPersistenceError {
            if let critical = error.criticalPersistenceError {
                reportCriticalPersistenceFailure(critical)
            } else {
                logBridgeServiceWarning(error.description)
            }
            return
        } catch let error as CodexBackendFailure {
            // Mirror the generic catch's cancellation detection: a /cancel
            // that already cleared the job (or marked it canceling) must not
            // repaint the thread as failed or text an error for the backend's
            // teardown failure.
            if activeJobStatus(jobId: jobId) == .canceling || findActiveJob(jobId: jobId) == nil {
                markThreadIdle(threadKey)
                clearActiveJob(jobId: jobId)
                return
            }
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.failed)
                job.lastObservedSummary = error.blockedText ?? error.message
            }
            attemptCriticalStateMutation { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.status = ThreadStatus.failed.rawValue
                }
                var session = state.codexSession
                session.lastErrorAt = DateCodec.iso(now())
                state.codexSession = session
            }
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: error.blockedText ?? error.message, jobId: jobId, forcedStatus: "failed")
            do {
                _ = try await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service, text: taggedText(failureText(error), threadKey: threadKey), threadKey: threadKey)
            } catch {
                reportNonpropagatingOperationError(error)
            }
        } catch {
            // Cancel-before-pid race: a /cancel can cancel the Swift task (or
            // clear the job) before the backend reports a pid. Treat that as
            // cancellation — no failed thread status, no "I hit an error" text.
            if activeJobStatus(jobId: jobId) == .canceling
                || error is CancellationError
                || findActiveJob(jobId: jobId) == nil {
                markThreadIdle(threadKey)
                clearActiveJob(jobId: jobId)
                return
            }
            let detail = String(describing: error)
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.failed)
                job.lastObservedSummary = detail
            }
            attemptCriticalStateMutation { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.status = ThreadStatus.failed.rawValue
                }
                var session = state.codexSession
                session.lastErrorAt = DateCodec.iso(now())
                state.codexSession = session
            }
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: detail, jobId: jobId, forcedStatus: "failed")
            do {
                _ = try await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service, text: taggedText("I hit an error while working on that:\n\(detail)", threadKey: threadKey), threadKey: threadKey)
            } catch {
                reportNonpropagatingOperationError(error)
            }
        }
        clearActiveJob(jobId: jobId)
    }

    private func markThreadIdle(_ threadKey: String) {
        attemptCriticalStateMutation { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.status = ThreadStatus.idle.rawValue
            }
        }
    }

    private func invokeCodexWithRecovery(config: BridgeConfig, request: PromptRequest, jobId: String, threadKey: String, replySink: ReplySink, recipient: String, service: String) async throws -> String {
        let nowDate = now()
        let thread = state.thread(forKey: threadKey)
        let sessionId: String?
        if thread?.timeSliceId != nil {
            // Slice identity, not current wall-clock liveness, owns resume.
            // This lets delayed Messages reactivate the exact historical task.
            sessionId = thread?.codexThreadId
        } else {
            let expired = thread.map { $0.isExpired(now: nowDate) || $0.codexThreadId == nil } ?? true
            sessionId = expired ? nil : thread?.codexThreadId
        }
        return try await invokeCodex(config: config, request: request, sessionId: sessionId, jobId: jobId, threadKey: threadKey, replySink: replySink, recipient: recipient, service: service)
    }

    private func invokeCodex(config: BridgeConfig, request: PromptRequest, sessionId: String?, jobId: String, threadKey: String, replySink: ReplySink, recipient: String, service: String) async throws -> String {
        var backendConfig = config
        if let threadCwd = state.thread(forKey: threadKey)?.cwd {
            backendConfig.codex.cwd = threadCwd
        }
        let backend: any CodexBackend = useDefaultCodexBackend
            ? makeDefaultCodex(backendConfig, interactiveCallbackResponder(jobId: jobId, replySink: replySink, recipient: recipient, service: service, config: config))
            : makeCodex(backendConfig)
        let result = try await backend.invoke(request, sessionId: sessionId) { [weak self] event in
            guard let self else { return }
            self.handleCodexStreamEvent(event, jobId: jobId, threadKey: threadKey, config: config, replySink: replySink, recipient: recipient, service: service)
        }
        let ttlMs = config.codex.effectiveThreadTtlMs
        try mutateStateAndSave { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.codexThreadId = result.sessionId ?? thread.codexThreadId
                if thread.timeSliceId == nil && thread.pinned != true {
                    thread.expiresAt = DateCodec.iso(now().addingTimeInterval(Double(ttlMs) / 1000))
                }
            }
        }
        updateActiveJob(jobId: jobId) { job in
            job.codexSessionId = result.sessionId ?? job.codexSessionId
            job.outputPath = result.outputPath
            job.setStatus(.running)
        }
        return result.text
    }

    package func sendOutgoingReply(_ text: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig, request: PromptRequest, threadKey: String? = nil) async throws {
        let safeText = safeUserVisibleText(text)
        let outgoing = prepareOutgoingReply(safeText, config: config)
        // Tag after directive parsing so 【thread】 prefixes never corrupt
        // BRIDGE_ATTACH extraction; taggedText no-ops while a single thread
        // is live.
        let tag = { (body: String) -> String in
            guard let threadKey else { return body }
            return self.taggedText(body, threadKey: threadKey)
        }
        if !outgoing.attachments.isEmpty {
            for attachment in outgoing.attachments {
                do {
                    try await sendAttachmentRecording(replySink, recipient: recipient, service: service, filePath: attachment, threadKey: threadKey)
                } catch let error as OutboundPostTransportPersistenceError {
                    throw error
                } catch {
                    throw StoreError.validation("Could not send attachment \(attachment): \(error)")
                }
            }
            if !outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(outgoing.text), threadKey: threadKey)
            }
        } else {
            if !outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(outgoing.text), threadKey: threadKey)
            }
            if outgoing.text.isEmpty {
                try await sendReplyRecording(replySink, recipient: recipient, service: service, text: tag(safeText), threadKey: threadKey)
            }
        }
    }

    /// Returns the delivery guid recorded for the send (nil when the sink's
    /// evidence carries none), so callers can bind follow-up behavior — like
    /// tapback answers — to the exact message that was sent.
    @discardableResult
    package func sendReplyRecording(_ replySink: ReplySink, recipient: String, service: String, text: String, threadKey: String? = nil, kind: SentMessageKind = .reply) async throws -> String? {
        let attemptId = try recordOutboundSendStarted(kind: "text", recipient: recipient, service: service, artifact: nil, body: text)
        let evidence: OutboundDeliveryEvidence
        do {
            evidence = try await replySink.sendReply(recipient: recipient, service: service, text: text)
        } catch {
            try recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
        do {
            try recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            try indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: kind)
        } catch {
            throw OutboundPostTransportPersistenceError(error)
        }
        return evidence.dbGuid
    }

    package func sendAttachmentRecording(_ replySink: ReplySink, recipient: String, service: String, filePath: String, threadKey: String? = nil) async throws {
        let attemptId = try recordOutboundSendStarted(kind: "attachment", recipient: recipient, service: service, artifact: filePath)
        let evidence: OutboundDeliveryEvidence
        do {
            evidence = try await replySink.sendAttachment(recipient: recipient, service: service, filePath: filePath)
        } catch {
            try recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
        do {
            try recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            try recordOutboundMediaRef(recipient: recipient, service: service, filePath: filePath, evidence: evidence)
            try indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: .reply)
        } catch {
            throw OutboundPostTransportPersistenceError(error)
        }
    }

    private func indexSentMessageGuid(evidence: OutboundDeliveryEvidence, threadKey: String?, kind: SentMessageKind) throws {
        if let threadKey, let guid = evidence.dbGuid {
            try mutateStateAndSave { state in
                state.appendSentMessageRef(SentMessageRef(guid: guid, threadKey: threadKey, sentAt: DateCodec.iso(now()), kind: kind))
            }
        }
    }

    private func recordOutboundSendStarted(kind: String, recipient: String, service: String, artifact: String?, body: String? = nil) throws -> String {
        let attemptId = UUID().uuidString
        try mutateStateAndSave { state in
            state.lastOutboundSend = OutboundSendRecord(
                attemptId: attemptId,
                kind: kind,
                recipient: recipient,
                service: service,
                artifact: artifact,
                body: body,
                status: "queued",
                startedAt: DateCodec.iso(now()),
                retryable: false
            )
        }
        return attemptId
    }

    private func recordOutboundSendCompleted(attemptId: String, evidence: OutboundDeliveryEvidence) throws {
        try mutateStateAndSave { state in
            guard state.lastOutboundSend?.attemptId == attemptId else { return }
            state.lastOutboundSend?.status = outboundSendCompletedStatus(evidence)
            state.lastOutboundSend?.completedAt = DateCodec.iso(now())
            state.lastOutboundSend?.retryable = false
            state.lastOutboundSend?.evidence = evidence
            state.lastOutboundSend?.error = nil
        }
    }

    private func recordOutboundSendFailed(attemptId: String, error: Error, retryable: Bool) throws {
        try mutateStateAndSave { state in
            guard state.lastOutboundSend?.attemptId == attemptId else { return }
            state.lastOutboundSend?.status = "failed"
            state.lastOutboundSend?.completedAt = DateCodec.iso(now())
            state.lastOutboundSend?.retryable = retryable
            if let failure = error as? OutboundDeliveryFailure {
                state.lastOutboundSend?.evidence = failure.evidence
                state.lastOutboundSend?.error = failure.description
            } else {
                state.lastOutboundSend?.error = String(describing: error)
            }
        }
    }

    private func outboundSendCompletedStatus(_ evidence: OutboundDeliveryEvidence) -> String {
        if let error = evidence.dbError, error != 0 { return "failed" }
        if let rowId = evidence.dbRowId, rowId > 0 {
            if let delivered = evidence.dateDelivered, delivered > 0 { return "delivered" }
            return "dbObserved"
        }
        return "sentToMessages"
    }

    func lastOutboundSendStatusText() -> String {
        outboundSendStatusText(state.lastOutboundSend)
    }

    func recordInboundMediaRefs(_ message: MessageItem) throws {
        for attachment in message.attachments where attachment.kind == "image" {
            guard let path = attachment.absolutePath else { continue }
            try appendRecentMediaRef(RecentMediaRef(
                direction: "inbound",
                rowId: message.rowId,
                handleId: message.handleId,
                service: message.service,
                path: path,
                transferName: attachment.transferName,
                kind: attachment.kind,
                createdAt: message.receivedAt ?? DateCodec.iso(now()),
                exists: FileManager.default.fileExists(atPath: path)
            ))
        }
    }

    private func recordOutboundMediaRef(recipient: String, service: String, filePath: String, evidence: OutboundDeliveryEvidence) throws {
        guard imageKindForPath(filePath) == "image" else { return }
        try appendRecentMediaRef(RecentMediaRef(
            direction: "outbound",
            rowId: evidence.dbRowId,
            handleId: recipient,
            service: service,
            path: filePath,
            transferName: URL(fileURLWithPath: filePath).lastPathComponent,
            kind: "image",
            createdAt: DateCodec.iso(now()),
            exists: FileManager.default.fileExists(atPath: filePath)
        ))
    }

    private func appendRecentMediaRef(_ ref: RecentMediaRef) throws {
        try mutateStateAndSave { state in
            var refs = state.recentMediaRefs ?? []
            refs.removeAll { $0.direction == ref.direction && $0.rowId == ref.rowId && $0.path == ref.path && $0.handleId == ref.handleId }
            refs.append(ref)
            state.recentMediaRefs = Array(refs.suffix(30))
        }
    }

    private func shouldAskForMissingSourceImage(_ batch: PendingBatch) -> Bool {
        guard batch.items.allSatisfy({ $0.attachments.isEmpty }) else { return false }
        let text = batch.items.map(\.text).joined(separator: "\n")
        guard promptReferencesPreviousImage(text) else { return false }
        return latestEligibleRecentImage(for: batch.handleId, service: batch.service, in: state.recentMediaRefs ?? []) == nil
    }

    private func recoverPreviousImageReferenceIfNeeded(for batch: PendingBatch) async throws {
        guard batch.items.allSatisfy({ $0.attachments.isEmpty }) else { return }
        let text = batch.items.map(\.text).joined(separator: "\n")
        guard promptReferencesPreviousImage(text) else { return }
        guard let latest = latestExistingImageRef(for: batch.handleId, service: batch.service) else { return }
        if appServerSupportedLocalImagePath(latest.path) {
            return
        }
        guard let convertedPath = try await appServerCompatibleImagePath(
            latest.path,
            conversion: appServerImageConversion
        ) else { return }
        try appendRecentMediaRef(RecentMediaRef(
            direction: latest.direction,
            rowId: latest.rowId,
            handleId: latest.handleId,
            service: latest.service,
            path: convertedPath,
            transferName: URL(fileURLWithPath: convertedPath).lastPathComponent,
            kind: latest.kind,
            createdAt: DateCodec.iso(now()),
            exists: FileManager.default.fileExists(atPath: convertedPath)
        ))
        state = try stores.state.load()
    }

    private func latestExistingImageRef(for handleId: String, service: String) -> RecentMediaRef? {
        latestEligibleRecentImage(
            for: handleId,
            service: service,
            in: state.recentMediaRefs ?? [],
            requiresAppServerCompatibility: false
        )
    }

    private func imageKindForPath(_ path: String) -> String? {
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp"]
        return imageExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased()) ? "image" : nil
    }

    func hasUsableRecentMedia(direction: String, recipient: String, service: String) -> Bool {
        latestEligibleRecentImage(
            for: recipient,
            service: service,
            direction: direction,
            in: state.recentMediaRefs ?? []
        ) != nil
    }

    private func handleCodexStreamEvent(_ event: CodexStreamEvent, jobId: String, threadKey: String, config: BridgeConfig, replySink: ReplySink, recipient: String, service: String) {
        let message: String?
        let immediate: Bool
        var kind = SentMessageKind.progress
        switch event {
        case .processStarted(let pid):
            updateActiveJob(jobId: jobId) { job in
                job.codexPid = pid
                job.setStatus(.running)
                job.lastEventAt = DateCodec.iso(now())
            }
            return
        case .sessionStarted(let sessionId):
            updateActiveJob(jobId: jobId) { job in
                job.codexSessionId = sessionId
                job.lastEventAt = DateCodec.iso(now())
            }
            attemptCriticalStateMutation { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.codexThreadId = sessionId
                }
            }
            return
        case .turnStarted(let turnId):
            updateActiveJob(jobId: jobId) { job in
                job.codexTurnId = turnId
                job.lastEventAt = DateCodec.iso(now())
                job.lastObservedSummary = "Codex turn started."
            }
            return
        case .progress(let text):
            message = text
            immediate = false
        case .question(let text):
            message = text
            immediate = true
            kind = .question
            updateActiveJob(jobId: jobId) { $0.setStatus(.waitingForUser) }
        case .blocker(let text):
            message = safeUserVisibleBlockerText(text) ?? internalBridgeLeakReplacement
            immediate = true
            updateActiveJob(jobId: jobId) { $0.setStatus(isRecoverablePermissionBlock(message ?? "") ? .waitingForPermission : .failed) }
        }
        guard let message, shouldSendProgress(jobId: jobId, config: config, immediate: immediate) else {
            if let message {
                updateActiveJob(jobId: jobId) { job in
                    job.lastObservedSummary = message
                    job.lastEventAt = DateCodec.iso(now())
                }
            }
            return
        }
        updateActiveJob(jobId: jobId) { job in
            job.lastObservedSummary = message
            job.lastProgressAt = DateCodec.iso(now())
            job.lastUserUpdateAt = DateCodec.iso(now())
            job.lastEventAt = DateCodec.iso(now())
        }
        let sendKind = kind
        Task {
            do {
                _ = try await self.sendReplyRecording(replySink, recipient: recipient, service: service, text: self.taggedText(message, threadKey: threadKey), threadKey: threadKey, kind: sendKind)
            } catch {
                self.reportNonpropagatingOperationError(error)
            }
        }
    }

    private func shouldSendProgress(jobId: String, config: BridgeConfig, immediate: Bool) -> Bool {
        if immediate { return true }
        guard config.effectiveLongTaskProgressIntervalMs >= 0 else { return false }
        guard let job = findActiveJob(jobId: jobId) else { return false }
        let anchor = DateCodec.parse(job.lastUserUpdateAt)
            ?? DateCodec.parse(job.lastProgressAt)
            ?? DateCodec.parse(job.startedAt)
            ?? now()
        let interval = TimeInterval(config.effectiveLongTaskProgressIntervalMs) / 1000
        return now().timeIntervalSince(anchor) >= interval
    }

    private func findActiveJob(jobId: String) -> ActiveJob? {
        let snapshot = stateBox.snapshot()
        return (snapshot.threads ?? []).first { $0.activeJob?.jobId == jobId }?.activeJob
    }

    private func updateActiveJob(jobId: String, _ update: (inout ActiveJob) -> Void) {
        attemptCriticalStateMutation { state in
            guard let key = state.threads?.first(where: { $0.activeJob?.jobId == jobId })?.key else { return }
            state.updateThread(key: key, now: now()) { thread in
                guard var job = thread.activeJob, job.jobId == jobId else { return }
                update(&job)
                thread.activeJob = job
            }
        }
    }

    private func activeJobStatus(jobId: String) -> ActiveJobStatus? {
        findActiveJob(jobId: jobId)?.statusKind
    }

    private func clearActiveJob(jobId: String) {
        unregisterActiveCodexTask(jobId: jobId)
        attemptCriticalStateMutation { state in
            guard let key = state.threads?.first(where: { $0.activeJob?.jobId == jobId })?.key else { return }
            state.updateThread(key: key, now: now()) { thread in
                thread.activeJob = nil
                if thread.timeSliceId != nil, thread.isExpired(now: now()) {
                    thread.closedAt = DateCodec.iso(now())
                    thread.status = ThreadStatus.idle.rawValue
                }
            }
        }
    }

    /// `/cancel` targeting: an anchored running thread wins; otherwise the
    /// sole running thread (legacy behavior); several running threads cancel
    /// nothing and ask the user to anchor a /cancel to the thread they mean.
    func cancelActiveJob(anchorKey: String? = nil) -> String {
        let running = state.runningThreads()
        if let anchorKey, let anchored = running.first(where: { $0.key == anchorKey }) {
            return cancelJob(threadKey: anchored.key)
        }
        if let anchorKey, let anchoredThread = state.thread(forKey: anchorKey), anchoredThread.closedAt == nil {
            // An anchored /cancel must never redirect to a different
            // thread's job; falling through here would kill whichever
            // other thread happens to be running.
            return "No active job is running in 【\(anchoredThread.displayName)】."
        }
        if running.count > 1 {
            let names = running.map { "【\($0.displayName)】" }.joined(separator: ", ")
            return "Multiple threads are running: \(names). Reply to one of that thread's messages with /cancel to pick it."
        }
        return cancelJob(threadKey: running.first?.key)
    }

    /// Cancels one thread's job (pid kill + task cancel + thread mutation),
    /// preserving the legacy no-job/pending-prompt replies when no thread is
    /// targeted. A pending interactive callback is canceled only when it
    /// belongs to the targeted job (or when no job is targeted at all,
    /// matching the legacy single-job behavior); a different running job's
    /// pending prompt is left untouched. Smoke callbacks are created with a
    /// nil jobId and are deliberately swept by any targeted cancel.
    private func cancelJob(threadKey: String?) -> String {
        let pendingCallback = state.pendingInteractiveCallback
        let targetJobId = threadKey.flatMap { state.thread(forKey: $0)?.activeJob?.jobId }
        let callbackWasPending = pendingCallback?.status == "pending"
            && (threadKey == nil || pendingCallback?.jobId == nil || pendingCallback?.jobId == targetJobId)
        if callbackWasPending {
            // Persist the terminal callback status before clearing it: the
            // concurrent-save merge only lets a cleared callback stay cleared
            // when the disk side last saw a terminal status.
            attemptCriticalStateMutation { state in
                _ = state.cancelPendingInteractiveCallback(failureText: "Canceled by /cancel from Messages.")
            }
        }
        let transition = attemptCriticalStateMutation { state -> CancelTransition in
            // Clearing skips only a pending callback owned by a different
            // job; terminal leftovers are swept like the legacy path did.
            let shouldClearCallback = callbackWasPending || state.pendingInteractiveCallback?.status != "pending"
            guard let threadKey,
                  let thread = state.thread(forKey: threadKey),
                  let job = thread.activeJob,
                  let jobId = job.jobId else {
                if shouldClearCallback {
                    state.clearPendingInteractiveCallback()
                }
                return CancelTransition(
                    message: callbackWasPending ? "Canceled the pending Codex prompt." : "No active job is running.",
                    processPid: nil,
                    cancelTaskJobId: nil
                )
            }
            let suffix = " in 【\(thread.displayName)】"
            if let pid = job.codexPid {
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.activeJob?.setStatus(.canceling)
                }
                if shouldClearCallback {
                    state.clearPendingInteractiveCallback()
                }
                return CancelTransition(
                    message: callbackWasPending ? "Canceling the active Codex job\(suffix) and pending prompt." : "Canceling the active Codex job\(suffix).",
                    processPid: pid,
                    cancelTaskJobId: jobId
                )
            }
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.activeJob = nil
                thread.status = ThreadStatus.idle.rawValue
            }
            if shouldClearCallback {
                state.clearPendingInteractiveCallback()
            }
            return CancelTransition(
                message: callbackWasPending ? "Canceled the active Codex job\(suffix) and pending prompt." : "Canceled the active Codex job\(suffix).",
                processPid: nil,
                cancelTaskJobId: jobId
            )
        } ?? CancelTransition(message: "I couldn't update bridge state to cancel the job.", processPid: nil, cancelTaskJobId: nil)
        if let pid = transition.processPid {
            _ = terminateProcessTree(rootPid: pid)
        }
        if let jobId = transition.cancelTaskJobId {
            activeCodexTask(forJobId: jobId)?.cancel()
        }
        return transition.message
    }

    /// Runs after the legacy migration, so every persisted job lives inside
    /// its owning thread by the time this executes.
    private func recoverActiveJobOnStartup() {
        let nowDate = now()
        let keysWithJobs = (state.threads ?? []).filter { $0.activeJob != nil }.map(\.key)
        guard !keysWithJobs.isEmpty else { return }
        attemptCriticalStateMutation { state in
            for key in keysWithJobs {
                state.updateThread(key: key, now: nowDate) { thread in
                    guard var job = thread.activeJob else { return }
                    if let pid = job.codexPid, self.processIsRunning(pid) {
                        job.status = job.status ?? ActiveJobStatus.running.rawValue
                        job.lastObservedSummary = job.lastObservedSummary ?? "Recovered a running Codex process after helper restart."
                    } else {
                        job.setStatus(.failed)
                        job.lastObservedSummary = "The helper restarted while this job was active, and the Codex process is no longer running."
                    }
                    thread.activeJob = job
                }
            }
        }
    }

    private func recoverDetachedActiveJobIfNeeded(config: BridgeConfig) async throws {
        let snapshot = stateBox.snapshot()
        let detachedKeys = (snapshot.threads ?? []).compactMap { thread -> String? in
            guard let job = thread.activeJob, let jobId = job.jobId else { return nil }
            guard activeCodexTask(forJobId: jobId) == nil else { return nil }
            guard let pid = job.codexPid, !processIsRunning(pid) else { return nil }
            let lastActivity = DateCodec.parse(job.lastEventAt) ?? DateCodec.parse(job.startedAt) ?? now()
            guard now().timeIntervalSince(lastActivity) >= 30 else { return nil }
            return thread.key
        }
        for key in detachedKeys {
            guard let job = stateBox.snapshot().thread(forKey: key)?.activeJob else { continue }
            let recoverableBatch = job.recoverableBatch
            try mutateStateAndSave { state in
                state.updateThread(key: key, now: now()) { thread in
                    thread.activeJob = nil
                    thread.status = ThreadStatus.failed.rawValue
                }
                state.setLastRecoverablePromptBatch(recoverableBatch)
            }
            if let recipient = job.recipient, let service = job.service {
                let retryHint = recoverableBatch == nil ? "Please send the request again." : "Reply \"try again\" to rerun the original request."
                do {
                    _ = try await sendReplyRecording(
                        makeReplySink(config), recipient: recipient, service: service,
                        text: taggedText("That active job stopped before it could finish, so I cleared it. \(retryHint)", threadKey: key),
                        threadKey: key, kind: .progress
                    )
                } catch {
                    reportNonpropagatingOperationError(error)
                }
            }
        }
    }

    private func processIsRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }
}

private func runAsyncBlocking<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = LockedResultBox<T>()
    Task {
        do {
            box.set(.success(try await operation()))
        } catch {
            box.set(.failure(error))
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.get()
}

private final class LockedResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?

    func set(_ value: Result<T, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> T {
        lock.lock()
        defer { lock.unlock() }
        return try result!.get()
    }
}

private struct CancelTransition {
    var message: String
    var processPid: Int32?
    var cancelTaskJobId: String?
}

internal func bridgeLocalCommandName(_ text: String) -> String? {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["/codex status", "/codex status verbose", "/codex open", "/codex history", "/codex automations", "/codex gates", "/codex gates verbose", "/codex trusted-gates", "/codex trusted-gates runbook", "/codex retry-last-send"].contains(normalized) || isCodexSmokeCommand(normalized) {
        return "/codex"
    }
    let command = normalized.split(separator: " ").first.map(String.init)
    guard let command, command != "/codex", BridgeConstants.localCommands.contains(command) else { return nil }
    return command
}

private func localCommandName(_ text: String) -> String? {
    bridgeLocalCommandName(text)
}

private func isCodexSmokeCommand(_ text: String) -> Bool {
    let subcommand = codexSmokeSubcommand(text)
    return supportedBridgeCodexSmokeSubcommands.contains(subcommand)
}

func codexSmokeSubcommand(_ text: String) -> String {
    let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: " ").map(String.init)
    guard parts.count == 3, parts[0] == "/codex", parts[1] == "smoke" else { return "" }
    return parts[2]
}

private let supportedBridgeCodexSmokeSubcommands: Set<String> = [
    "text",
    "attachment",
    "bridge-attach",
    "generated-image",
    "edit-image-check",
    "automation",
    "callback",
    "app-server-callback",
    "mcp-elicitation-callback",
    "app-server",
    "inbound-image-check",
    "outbound-image-check",
    "chrome",
    "browser",
    "computer-use",
    "reply-anchor",
    "tapback"
]

private func failureText(_ error: CodexBackendFailure) -> String {
    if let blocked = error.blockedText {
        let safeBlocked = safeUserVisibleBlockerText(blocked) ?? "The bridge suppressed an unsafe internal diagnostic instead of texting it."
        return "Codex was blocked by a local permission or automation request:\n\(safeBlocked)"
    }
    if error.timedOut {
        return "I hit the bridge timeout while working on that. Please try again."
    }
    return "I hit an error while working on that. Please try again."
}

private func isRetryLastPromptText(_ text: String) -> Bool {
    let normalized = canonicalPromptText(text)
    let exact = [
        "again",
        "retry",
        "try again",
        "ok try again",
        "okay try again",
        "please try again",
        "please retry",
        "retry that",
        "try that again",
        "rerun that",
        "run that again"
    ]
    return exact.contains(normalized)
}

internal func configForPrompt(_ config: BridgeConfig, request: PromptRequest) -> BridgeConfig {
    guard usesLongTaskTimeout(request.promptText) else { return config }
    var adjusted = config
    adjusted.timeoutMs = max(config.timeoutMs, config.sessionTtlMs)
    return adjusted
}

/// Phase 5 bridge-context digest: a compact, bounded block prepended once
/// per prompt (inside the instruction area, never per-message noise) that
/// tells the session what the bridge already knows — the primary thread,
/// other live threads, and automation routes — built purely from existing
/// state with no extra model calls. This is what lets "update my TODO
/// thread" resolve in prose: the agent sees the name and can act.
///
/// Bounds: at most 5 lines total; the primary line, at most 4 other
/// threads, at most 5 routes (with a "+N more" tail); summaries truncated
/// to 80 chars. Empty sections are omitted; nil when there is nothing.
// TODO: Scope this digest to the sender for multi-sender setups, following
// the dispatcher's precedent (its registry digest filters threads by
// batch.handleId/service before prompting).
internal func bridgeContextDigest(state: BridgeState, staleAfterMs: Int, now: Date) -> String? {
    func describe(_ thread: BridgeThread) -> String {
        let summary = thread.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !summary.isEmpty else { return thread.displayName }
        return "\(thread.displayName) (\(truncateForMessages(summary, limit: 80)))"
    }
    let live = state.liveThreads(now: now).sorted { $0.lastActivityAt > $1.lastActivityAt }
    let primary = live.first { $0.pinned != true }
    var lines: [String] = []
    if let primary {
        lines.append("primary thread \(describe(primary)).")
    }
    let others = live.filter { $0.key != primary?.key }.prefix(4)
    if !others.isEmpty {
        lines.append("Other live threads: \(others.map(describe).joined(separator: "; ")).")
    }
    let routes = state.automationRoutes ?? []
    if !routes.isEmpty {
        let shown = routes.prefix(5).map { route in
            "\(route.name) (\(codexAutomationRouteIsStale(route, staleAfterMs: staleAfterMs, now: now) ? "stale" : "healthy"))"
        }
        let tail = routes.count > 5 ? "; +\(routes.count - 5) more" : ""
        lines.append("Automation routes: \(shown.joined(separator: ", "))\(tail).")
    }
    guard !lines.isEmpty else { return nil }
    lines = Array(lines.prefix(5))
    lines[0] = "Bridge context: \(lines[0])"
    return lines.joined(separator: "\n")
}

/// Prepends the digest exactly once, separated from the user prompt.
internal func promptTextWithBridgeContext(digest: String?, promptText: String) -> String {
    guard let digest, !digest.isEmpty else { return promptText }
    return "\(digest)\n\n\(promptText)"
}

internal func usesLongTaskTimeout(_ promptText: String) -> Bool {
    let text = promptText.lowercased()
    let longTaskHints = [
        "long-running",
        "long running",
        "until ",
        "keep going",
        "keep working",
        "play ",
        "monitor ",
        "watch ",
        "wait ",
        "run for",
        "for an hour",
        "for 1 hour",
        "for two hours",
        "for 2 hours",
        "once you",
        "when you",
        "after you"
    ]
    return longTaskHints.contains { text.contains($0) }
}

internal let missingInboundAttachmentDeferWindowSeconds: TimeInterval = 30

internal func shouldDeferMessageForMissingAttachments(
    _ message: MessageItem,
    now: Date,
    deferWindowSeconds: TimeInterval = missingInboundAttachmentDeferWindowSeconds
) -> Bool {
    guard !message.attachments.isEmpty,
          let receivedAt = message.receivedAt.flatMap(DateCodec.parse),
          now.timeIntervalSince(receivedAt) <= deferWindowSeconds else {
        return false
    }
    return message.attachments.contains { attachment in
        guard let path = attachment.absolutePath else { return false }
        return !FileManager.default.fileExists(atPath: path)
    }
}

/// Follow-up prompt queued when a 👎 lands on an idle thread's reply.
internal let tapbackRethinkPromptText = "The user rejected your previous answer with a thumbs-down. Stop and rethink the approach, then revise."

/// One-line acknowledgment texted (once per batch open) when an anchored
/// message is queued behind a RUNNING thread's current job.
internal let steeringQueuedAckText = "(queued — applies when the current step finishes)"

internal let emptyTrustedSendersWarningText = "No trusted senders configured: the bridge is running but will ignore all inbound messages until one is added via Trusted Senders or mossctl."

internal func shouldWarnEmptyTrustedSenders(config: BridgeConfig) -> Bool {
    config.effectiveTrustedSenders.isEmpty
}

internal let pollIdleBackoffThresholdTicks = 30

internal func nextPollIntervalMs(currentMs: Int, idleTicks: Int, config: BridgeConfig, hasPendingWork: Bool) -> Int {
    let base = config.pollIntervalMs
    guard config.effectivePollIdleBackoffEnabled, !hasPendingWork, idleTicks > pollIdleBackoffThresholdTicks else {
        return base
    }
    let cap = max(base, config.effectivePollIdleMaxIntervalMs)
    let grown = Double(max(base, currentMs)) * 1.5
    return min(cap, max(base, Int(grown.rounded())))
}

internal let streamPublishLedgerTTLSeconds: TimeInterval = 7 * 24 * 60 * 60

internal func streamPublishStatusIsTerminal(_ status: String) -> Bool {
    status == StreamPublishStatus.succeeded || status == StreamPublishStatus.failed
}

internal func prunedStreamPublishLedger(
    _ ledger: [String: StreamPublishRecord],
    now: Date,
    maxAgeSeconds: TimeInterval = streamPublishLedgerTTLSeconds
) -> [String: StreamPublishRecord] {
    ledger.filter { _, record in
        guard streamPublishStatusIsTerminal(record.status) else { return true }
        guard let timestamp = DateCodec.parse(record.finishedAt ?? record.receivedAt) else { return true }
        return now.timeIntervalSince(timestamp) <= maxAgeSeconds
    }
}

internal func outgoingAttachmentsWereRequested(in promptText: String) -> Bool {
    let text = promptText.lowercased()
    let attachmentRequestHints = [
        "send me ",
        "send back",
        "send it back",
        "send over",
        "send it over",
        "send this over",
        "send that over",
        "send the file",
        "send a file",
        "send an attachment",
        "send the attachment",
        "send the image",
        "send an image",
        "send a screenshot",
        "attach ",
        "as an attachment",
        "return an attachment",
        "return the attachment",
        "return the file",
        "return it as a file",
        "text me the file",
        "share the file",
        "share it back"
    ]
    return attachmentRequestHints.contains { text.contains($0) }
}
