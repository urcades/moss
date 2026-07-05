import Foundation

public typealias BridgeDefaultCodexFactory = (_ config: BridgeConfig, _ interactiveCallbackResponder: CodexInteractiveCallbackResponder?) -> any CodexBackend

public final class BridgeService: @unchecked Sendable {
    let paths: RuntimePaths
    let stores: RuntimeStores
    private let makeSource: (BridgeConfig) -> MessageSource
    let makeReplySink: (BridgeConfig) -> ReplySink
    let makeCodex: (BridgeConfig) -> any CodexBackend
    let makeDefaultCodex: BridgeDefaultCodexFactory
    private let streamPublisher: StreamPublisherRunner
    private let resolveStreamPublisherNPM: StreamPublishNPMResolver
    let useDefaultCodexBackend: Bool
    let now: () -> Date
    private let stateBox: BridgeStateBox
    private var stopped = false
    private let jobQueue = BridgeJobQueue()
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

    public init(
        paths: RuntimePaths = .current(),
        stores: RuntimeStores? = nil,
        makeSource: @escaping (BridgeConfig) -> MessageSource,
        makeReplySink: @escaping (BridgeConfig) -> ReplySink,
        makeCodex: @escaping (BridgeConfig) -> any CodexBackend,
        makeDefaultCodex: BridgeDefaultCodexFactory? = nil,
        streamPublisher: @escaping StreamPublisherRunner = runStreamPublisherProcess,
        resolveStreamPublisherNPM: @escaping StreamPublishNPMResolver = resolveStreamPublisherNPMPath,
        useDefaultCodexBackend: Bool = false,
        now: @escaping () -> Date = Date.init
    ) {
        self.paths = paths
        self.stores = stores ?? RuntimeStores(paths: paths)
        self.makeSource = makeSource
        self.makeReplySink = makeReplySink
        self.makeCodex = makeCodex
        self.makeDefaultCodex = makeDefaultCodex ?? { config, responder in
            CodexAppServerBackend(config: config, paths: paths, interactiveCallbackResponder: responder)
        }
        self.streamPublisher = streamPublisher
        self.resolveStreamPublisherNPM = resolveStreamPublisherNPM
        self.useDefaultCodexBackend = useDefaultCodexBackend
        self.now = now
        self.stateBox = BridgeStateBox(defaultBridgeState())
    }

    public convenience init(paths: RuntimePaths = .current()) {
        self.init(
            paths: paths,
            makeSource: { SQLiteMessageSource(dbPath: $0.messagesDbPath, trustedSenders: $0.effectiveTrustedSenders) },
            makeReplySink: { AppleMessagesReplySink(osascriptCommand: $0.osascriptCommand, chunkSize: $0.chunkSize, messagesDbPath: $0.messagesDbPath) },
            makeCodex: { CodexAppServerBackend(config: $0, paths: paths) },
            useDefaultCodexBackend: true
        )
    }

    public func initialize() async throws {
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
        }
        recoverActiveJobOnStartup()
        try validateConfig(config)
        backfillExistingAutomationRoutes(config: config)
        maybeStartCodexSurfaceCheck(config: config)
        var cursorState = state
        try await makeSource(config).initializeCursor(state: &cursorState)
        state = cursorState
        try stores.state.save(state)
    }

    public func runForever() async throws {
        try await initialize()
        var idleTicks = 0
        var currentIntervalMs = 0
        while !stopped {
            let didMeaningfulWork = try await tick()
            let config = try stores.config.load()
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
            try await Task.sleep(nanoseconds: UInt64(currentIntervalMs) * 1_000_000)
        }
    }

    public func stop() {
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
    public func tick() async throws -> Bool {
        let config = try stores.config.load()
        try await expireAndRecover(config: config)
        let fetchedMessages = try await processInboundMessages(config: config)
        syncPendingBatch()
        let ranQueuedJobs = try await drainQueue()
        await forwardAutomationCompletions(config: config)
        maybeStartCodexSurfaceCheck(config: config)
        try pruneExpiredStreamPublishLedger()
        try saveStateSnapshot()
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
            try mutateStateAndSave { state in
                state.lastProcessedGuid = message.guid
                state.lastProcessedRowId = message.rowId
            }
            recordInboundMediaRefs(message)
            await processIncoming(config: config, message: message)
        }
        return !messages.isEmpty
    }

    private func forwardAutomationCompletions(config: BridgeConfig) async {
        let sink = makeReplySink(config)
        // Reconcile first: adopting out-of-band automations through the
        // state box before the scan means the SAME pass below can already
        // forward their completed runs — no helper restart needed.
        await adoptOutOfBandAutomationsIfDue(config: config, sink: sink)
        _ = try? await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: sink,
            now: now(),
            maximumFilesToRead: 50,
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
        _ = try? await warnStaleAutomationRoutesOnce(
            stores: stores,
            staleAfterMs: config.effectiveAutomationStaleAfterMs,
            now: now(),
            applyStateMutation: applyAutomationStateMutation,
            sendWarning: { route, text in
                // The warning text already opens with the 【name】 tag; the
                // route's thread (when it exists) only anchors the send.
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
        let adopted = (try? adoptOutOfBandAutomationRoutes(
            automationsDir: paths.codexAutomationsDir,
            stores: stores,
            recipient: recipient,
            now: nowDate,
            applyStateMutation: applyAutomationStateMutation
        )) ?? []
        for route in adopted {
            logBridgeServiceInfo("Adopted out-of-band automation \(route.automationId) into routes; results will forward to \(route.recipient).")
            _ = try? await sendReplyRecording(
                sink,
                recipient: route.recipient,
                service: route.service,
                text: adoptedAutomationAnnouncementText(route),
                kind: .automation
            )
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
            let outcome = await runCodexSurfaceCheck(codexCommand: config.codex.command, tmpDir: self.paths.tmpDir)
            let decision = codexSurfaceCheckDecision(previous: self.state.codexSurfaceCheck, outcome: outcome, now: self.now())
            _ = try? self.mutateStateAndSave { state in
                state.codexSurfaceCheck = decision.state
            }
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
            _ = try? await self.sendReplyRecording(sink, recipient: recipient, service: "iMessage", text: warningText)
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
        // The legacy singular check covers the pre-fold window: this reads a
        // snapshot without mutating, so a freshly loaded old state may still
        // hold pendingBatch until the first batching mutation folds it.
        if state.pendingBatch != nil || state.pendingBatches?.isEmpty == false { return true }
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
        if FileManager.default.fileExists(atPath: url.path), let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private func processIncoming(config: BridgeConfig, message: MessageItem) async {
        if let associatedType = message.associatedMessageType {
            if TapbackKind(rawValue: associatedType) != nil {
                await handleTapback(message)
            } else {
                logBridgeServiceInfo("Ignoring associated message \(message.guid) with type \(associatedType): tapback removals (3000-band) and unknown types are no-ops.")
            }
            return
        }
        if shouldRouteToPendingInteractiveCallback(message) {
            jobQueue.enqueueInteractiveCallbackReply(message)
            return
        }
        if state.runningThreadKeys().isEmpty, replayLastRecoverableBatchIfRequested(message) {
            return
        }
        if let command = localCommandName(message.text), message.attachments.isEmpty {
            finalizePendingBatch()
            jobQueue.enqueueLocalCommand(command, message)
            return
        }
        let anchorKey = resolveAnchoredThreadKey(message)
        let openedBatch = appendToPendingBatch(config: config, message: message, threadKey: anchorKey)
        if openedBatch, let anchorKey, state.runningThreadKeys().contains(anchorKey) {
            await sendSteeringQueuedAck(config: config, message: message, threadKey: anchorKey)
        }
    }

    /// Task 3 steering ack (Phase 2): an anchored text routed to a RUNNING
    /// thread queues behind the current job, so tell the sender immediately.
    /// Callers gate on batch-open (the appended batch's item count hitting 1)
    /// so multi-message batches ack exactly once, and this is a direct send —
    /// not the throttled progress-update path — so the ack is throttle-exempt.
    private func sendSteeringQueuedAck(config: BridgeConfig, message: MessageItem, threadKey: String) async {
        try? await sendReplyRecording(
            makeReplySink(config),
            recipient: message.handleId,
            service: message.service,
            text: taggedText(steeringQueuedAckText, threadKey: threadKey),
            threadKey: threadKey,
            kind: .progress
        )
    }

    /// Phase 1 routing: inline-reply anchor or nothing.
    private func resolveAnchoredThreadKey(_ message: MessageItem) -> String? {
        guard let originator = message.threadOriginatorGuid,
              let key = state.threadKey(forSentGuid: originator),
              let thread = state.thread(forKey: key),
              thread.closedAt == nil else { return nil }
        return key
    }

    /// Tapback vocabulary v1 (Phase 2): resolves the tapback's target through
    /// the sent-message index and routes 👍/👎/❓ to their meanings; anything
    /// unlisted (loved/laughed/emphasized, unresolvable targets, closed
    /// threads) is an info-logged no-op. Public for tests (mirrors the
    /// sendReplyRecording precedent).
    public func handleTapback(_ message: MessageItem) async {
        guard let rawType = message.associatedMessageType, let tapback = TapbackKind(rawValue: rawType) else {
            logBridgeServiceInfo("Ignoring associated message \(message.guid) with type \(message.associatedMessageType?.description ?? "none"): not a tapback add.")
            return
        }
        guard let targetGuid = normalizedAssociatedMessageGuid(message.associatedMessageGuid) else {
            logBridgeServiceInfo("Ignoring \(tapback) tapback \(message.guid): it carries no associated message guid.")
            return
        }
        guard let ref = state.sentMessageIndex?.last(where: { $0.guid == targetGuid }) else {
            logBridgeServiceInfo("Ignoring \(tapback) tapback \(message.guid): target \(targetGuid) is not an indexed bridge-sent message (aged out or not bridge-sent).")
            return
        }
        guard let thread = state.thread(forKey: ref.threadKey), thread.closedAt == nil else {
            logBridgeServiceInfo("Ignoring \(tapback) tapback \(message.guid): thread \(ref.threadKey) is closed.")
            return
        }
        switch (tapback, ref.messageKind) {
        case (.liked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "yes")
        case (.disliked, .some(.question)):
            await answerPendingCallback(fromTapback: message, thread: thread, anchorGuid: targetGuid, answer: "no")
        case (.disliked, .some(.reply)), (.disliked, .some(.progress)):
            await steerThreadForDislike(fromTapback: message, threadKey: thread.key)
        case (.questioned, _):
            await sendThreadStatus(forTapback: message, threadKey: thread.key)
        default:
            logBridgeServiceInfo("No tapback action for \(tapback) on a \(ref.kind) message \(targetGuid) (vocabulary v1); ignoring.")
        }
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
            config = try stores.config.load()
        } catch {
            logBridgeServiceWarning("Dropping dislike tapback \(message.guid): could not load config (\(error)).")
            return
        }
        if state.runningThreadKeys().contains(threadKey) {
            let text = cancelJob(threadKey: threadKey)
            try? await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: text, threadKey: threadKey, kind: .reply)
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
            config = try stores.config.load()
        } catch {
            logBridgeServiceWarning("Dropping question tapback \(message.guid): could not load config (\(error)).")
            return
        }
        try? await sendReplyRecording(
            makeReplySink(config),
            recipient: message.handleId,
            service: message.service,
            text: tapbackThreadStatusText(thread),
            threadKey: threadKey,
            kind: .progress
        )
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
    private func plainWordsRelativeAge(of stamp: String) -> String {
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

    private func replayLastRecoverableBatchIfRequested(_ message: MessageItem) -> Bool {
        guard message.attachments.isEmpty, isRetryLastPromptText(message.text) else { return false }
        let anchorKey = resolveAnchoredThreadKey(message)
        let batch = stateBox.mutate { state -> PendingBatch? in
            state.takeLastRecoverablePromptBatch(for: message, anchorKey: anchorKey)
        }
        guard let batch else { return false }
        try? saveStateSnapshot()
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
    private func appendToPendingBatch(config: BridgeConfig, message: MessageItem, threadKey: String?) -> Bool {
        let messageDate = DateCodec.parse(message.receivedAt) ?? now()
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
    private func drainQueue() async throws -> Bool {
        var ranQueuedJob = false
        let cap: Int
        do {
            cap = try stores.config.load().codex.effectiveMaxConcurrentThreads
        } catch {
            logBridgeServiceWarning("drainQueue could not load config (\(error)); falling back to default maxConcurrentThreads \(BridgeConstants.defaultMaxConcurrentThreads).")
            cap = BridgeConstants.defaultMaxConcurrentThreads
        }
        while true {
            let running = state.runningThreadKeys()
            let job = jobQueue.dequeueNext { job in
                switch job {
                case .localCommand, .interactiveCallbackReply:
                    return false
                case .streamPublish:
                    return !running.isEmpty
                case .promptBatch(let batch):
                    if running.count >= cap { return true }
                    if let key = batch.threadKey, running.contains(key) { return true }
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

    /// Public for tests (mirrors the sendReplyRecording precedent): decides
    /// whether an inbound message is consumed as the pending callback's answer.
    public func shouldRouteToPendingInteractiveCallback(_ message: MessageItem) -> Bool {
        guard let callback = state.pendingInteractiveCallback,
              callback.status == "pending",
              callback.recipient == message.handleId,
              callback.service == message.service else {
            return false
        }
        if message.attachments.isEmpty, localCommandName(message.text) != nil {
            return false
        }
        // "/new <text>" is the Phase 3 new-thread escape hatch, deliberately
        // NOT a local command (bare "/new" is caught above): it must reach
        // startPromptBatch to force a fresh thread, so a pending callback
        // never swallows it as its answer.
        if message.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("/new ") {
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
        let config = try stores.config.load()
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
            try? mutateStateAndSave { state in
                state.setPendingInteractiveCallbackQuestionGuid(callbackId: callbackId, questionGuid: questionGuid)
            }
        }
        guard let answer = try waitForInteractiveCallbackAnswer(callbackId: callbackId, until: deadline) else {
            markInteractiveCallbackFinished(callbackId: callbackId, status: "timedOut", failureText: "Timed out waiting for a Messages reply.")
            // The turn continues with a cancel response, so the thread goes
            // back to running rather than staying parked on waitingForUser.
            setThreadStatus(.running, threadKey: owningKey)
            // Indexed as progress, not question: a timeout NOTICE must never
            // be able to bind a tapback answer to a later callback.
            try runAsyncBlocking {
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
        markInteractiveCallbackFinished(callbackId: callbackId, status: "completed", failureText: nil)
        return interactiveCallbackSuccessResponse(method: method, answer: answer, params: params)
    }

    private func waitForInteractiveCallbackAnswer(callbackId: String, until deadline: Date) throws -> String? {
        while Date() < deadline {
            let latest = try stores.state.load().pendingInteractiveCallback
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

    private func markInteractiveCallbackFinished(callbackId: String, status: String, failureText: String?) {
        let snapshots = stateBox.mutate { state -> [BridgeState] in
            guard state.markPendingInteractiveCallbackFinished(callbackId: callbackId, status: status, failureText: failureText) != nil else { return [] }
            let terminalState = state
            state.clearPendingInteractiveCallback()
            return [terminalState, state]
        }
        for snapshot in snapshots {
            try? stores.state.save(snapshot)
        }
    }

    private func handleLocalCommand(_ command: String, message: MessageItem) async throws {
        let config = try stores.config.load()
        if command == "/codex", message.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "/codex retry-last-send" {
            let text = try await retryLastOutboundSend(config: config)
            _ = try await makeReplySink(config).sendReply(recipient: message.handleId, service: message.service, text: text)
            try stores.state.save(state)
            return
        }
        if command == "/codex", isCodexSmokeCommand(message.text) {
            try await runCodexSmokeCommand(message.text, message: message, config: config)
            try stores.state.save(state)
            return
        }
        let anchorKey = resolveAnchoredThreadKey(message)
        let text = command == "/codex"
            ? try await runCodexCommand(message.text, config: config, recipient: message.handleId, service: message.service, anchorKey: anchorKey)
            : runLocalCommand(message.text, anchorKey: anchorKey)
        try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: text)
        try stores.state.save(state)
    }

    private func claimAndEnqueueStreamPublish(_ message: MessageItem) throws {
        let eventPaths = streamPublishEventPaths(paths: paths, guid: message.guid)
        let claimedAt = DateCodec.iso(now())
        let shouldEnqueue = stateBox.mutate { state -> Bool in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            if ledger[message.guid] != nil {
                state.streamPublishLedger = ledger
                return false
            }
            ledger[message.guid] = StreamPublishRecord(
                rowId: message.rowId,
                guid: message.guid,
                receivedAt: message.receivedAt ?? claimedAt,
                rawTextHash: streamPublishRawTextHash(message.text),
                attachmentIds: message.attachments.map(\.attachmentId),
                eventJsonPath: eventPaths.eventJson.path,
                resultJsonPath: eventPaths.resultJson.path,
                status: StreamPublishStatus.claimed,
                startedAt: nil,
                finishedAt: nil,
                exitCode: nil,
                stdoutTail: nil,
                stderrTail: nil,
                publicUrl: nil,
                commitHash: nil,
                failureReason: nil,
                rawText: message.text,
                sender: message.handleId,
                service: message.service,
                mediaWaitExpiresAt: nil,
                eventId: message.guid
            )
            state.streamPublishLedger = ledger
            return true
        }
        try saveStateSnapshot()
        if shouldEnqueue {
            jobQueue.enqueueStreamPublish(message)
        }
    }

    private func claimStreamPublishWaitingForMedia(_ message: MessageItem, config: BridgeConfig) async throws {
        let claimedAt = DateCodec.iso(now())
        let expiresAt = DateCodec.iso(now().addingTimeInterval(streamPublishPendingMediaTimeoutSeconds))
        let shouldReply = try mutateStateAndSave { state -> Bool in
            state.lastProcessedGuid = message.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, message.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            if ledger[message.guid] != nil {
                state.streamPublishLedger = ledger
                return false
            }
            let eventPaths = streamPublishEventPaths(paths: paths, guid: message.guid)
            ledger[message.guid] = StreamPublishRecord(
                rowId: message.rowId,
                guid: message.guid,
                receivedAt: message.receivedAt ?? claimedAt,
                rawTextHash: streamPublishRawTextHash(message.text),
                attachmentIds: [],
                eventJsonPath: eventPaths.eventJson.path,
                resultJsonPath: eventPaths.resultJson.path,
                status: StreamPublishStatus.waitingMedia,
                startedAt: nil,
                finishedAt: nil,
                exitCode: nil,
                stdoutTail: nil,
                stderrTail: nil,
                publicUrl: nil,
                commitHash: nil,
                failureReason: nil,
                rawText: message.text,
                sender: message.handleId,
                service: message.service,
                mediaWaitExpiresAt: expiresAt,
                eventId: message.guid
            )
            state.streamPublishLedger = ledger
            return true
        }
        if shouldReply {
            let displayText = streamPublishDisplayText(message.text)
            try await sendReplyRecording(makeReplySink(config), recipient: message.handleId, service: message.service, text: "Waiting for media for: \(displayText)")
        }
    }

    private func claimAndEnqueuePendingStreamPublishMedia(_ mediaMessage: MessageItem) throws -> Bool {
        let pending = state.streamPublishLedger?
            .filter { _, record in
                record.status == StreamPublishStatus.waitingMedia
                    && record.sender == mediaMessage.handleId
                    && record.service == mediaMessage.service
                    && record.finishedAt == nil
            }
            .min { lhs, rhs in
                lhs.value.rowId < rhs.value.rowId
            }
        guard let pending else { return false }
        let ledgerGuid = pending.key
        let record = pending.value
        let eventId = streamPublishCombinedEventId(textGuid: record.guid, mediaMessage: mediaMessage)
        let eventPaths = streamPublishEventPaths(paths: paths, guid: eventId)
        let syntheticMessage = MessageItem(
            rowId: record.rowId,
            guid: ledgerGuid,
            text: record.rawText ?? mediaMessage.text,
            handleId: record.sender ?? mediaMessage.handleId,
            service: record.service ?? mediaMessage.service,
            receivedAt: record.receivedAt,
            attachments: mediaMessage.attachments
        )
        try mutateStateAndSave { state in
            state.lastProcessedGuid = mediaMessage.guid
            state.lastProcessedRowId = max(state.lastProcessedRowId, mediaMessage.rowId)
            var ledger = state.streamPublishLedger ?? [:]
            guard var existing = ledger[ledgerGuid] else { return }
            existing.attachmentIds = mediaMessage.attachments.map(\.attachmentId)
            existing.eventJsonPath = eventPaths.eventJson.path
            existing.resultJsonPath = eventPaths.resultJson.path
            existing.eventId = eventId
            existing.mediaWaitExpiresAt = nil
            existing.status = StreamPublishStatus.claimed
            if existing.rawText == nil {
                existing.rawText = syntheticMessage.text
            }
            if existing.sender == nil {
                existing.sender = syntheticMessage.handleId
            }
            if existing.service == nil {
                existing.service = syntheticMessage.service
            }
            ledger[ledgerGuid] = existing
            state.streamPublishLedger = ledger
        }
        recordInboundMediaRefs(mediaMessage)
        jobQueue.enqueueStreamPublish(syntheticMessage)
        return true
    }

    private func handleStreamPublish(_ message: MessageItem) async throws {
        let config = try stores.config.load()
        let replySink = makeReplySink(config)
        if !message.attachments.isEmpty {
            try updateStreamPublishRecord(guid: message.guid) { record in
                record.status = StreamPublishStatus.waitingMedia
            }
        }
        let mediaResult = await waitForStableStreamPublishMedia(attachments: message.attachments)
        let media: [StreamPublishEventMedia]
        switch mediaResult {
        case .success(let readyMedia):
            media = readyMedia
        case .failure(let reason):
            try await failStreamPublish(message: message, phase: "media", reason: reason, processResult: nil, replySink: replySink)
            return
        }

        guard let record = state.streamPublishLedger?[message.guid],
              let eventJsonPath = record.eventJsonPath,
              let resultJsonPath = record.resultJsonPath else {
            try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Publish failed during state: missing stream publish ledger record.")
            return
        }

        do {
            try writeStreamPublishEvent(message: message, media: media, eventJson: URL(fileURLWithPath: eventJsonPath), eventId: record.eventId ?? message.guid)
        } catch {
            try await failStreamPublish(message: message, phase: "event_json", reason: String(describing: error), processResult: nil, replySink: replySink)
            return
        }

        let npmPath: String
        switch await resolveStreamPublisherNPM() {
        case .success(let resolvedPath):
            npmPath = resolvedPath
        case .failure(let reason):
            try await failStreamPublish(message: message, phase: "wrapper", reason: "Could not resolve npm: \(reason)", processResult: nil, replySink: replySink)
            return
        }

        let invocation = streamPublishInvocation(eventJsonPath: eventJsonPath, resultJsonPath: resultJsonPath, npmPath: npmPath)
        let startedAt = DateCodec.iso(now())
        try updateStreamPublishRecord(guid: message.guid) { record in
            record.status = StreamPublishStatus.running
            record.startedAt = startedAt
            record.eventJsonPath = eventJsonPath
            record.resultJsonPath = resultJsonPath
        }
        let processResult = await streamPublisher(invocation)
        let summary = parseStreamPublishResult(resultJsonPath: resultJsonPath, processResult: processResult)
        if summary.success, let publicUrl = summary.publicUrl {
            let finishedAt = DateCodec.iso(now())
            try updateStreamPublishRecord(guid: message.guid) { record in
                record.status = StreamPublishStatus.succeeded
                record.finishedAt = finishedAt
                record.exitCode = processResult.exitCode
                record.stdoutTail = sanitizedTail(processResult.stdout)
                record.stderrTail = sanitizedTail(processResult.stderr)
                record.publicUrl = publicUrl
                record.commitHash = summary.commitHash
                record.failureReason = nil
            }
            let commit = summary.commitHash.map(shortCommitHash) ?? "unknown"
            let crosspostLine = summary.crosspostSummary.map { "\n\($0)" } ?? ""
            try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Published: \(publicUrl)\nCommit: \(commit)\(crosspostLine)")
            return
        }
        let reason = summary.errorSummary ?? "Publisher failed without an error message."
        try await failStreamPublish(message: message, phase: summary.phase, reason: reason, processResult: processResult, replySink: replySink)
    }

    private func failStreamPublish(message: MessageItem, phase: String, reason: String, processResult: StreamPublishProcessResult?, replySink: ReplySink) async throws {
        let sanitizedReason = sanitizedTail(reason)
        let finishedAt = DateCodec.iso(now())
        try updateStreamPublishRecord(guid: message.guid) { record in
            record.status = StreamPublishStatus.failed
            record.finishedAt = finishedAt
            record.exitCode = processResult?.exitCode
            record.stdoutTail = processResult.map { sanitizedTail($0.stdout) }
            record.stderrTail = processResult.map { sanitizedTail($0.stderr) }
            record.failureReason = "\(phase): \(sanitizedReason)"
        }
        try await sendReplyRecording(replySink, recipient: message.handleId, service: message.service, text: "Publish failed during \(phase): \(sanitizedReason)")
    }

    private func expirePendingStreamPublishMediaIfNeeded(config: BridgeConfig) async throws {
        let nowDate = now()
        let nowString = DateCodec.iso(nowDate)
        var expired: [StreamPublishRecord] = []
        try mutateStateAndSave { state in
            var ledger = state.streamPublishLedger ?? [:]
            for (guid, record) in ledger where record.status == StreamPublishStatus.waitingMedia {
                guard let expiresAt = record.mediaWaitExpiresAt,
                      let deadline = DateCodec.parse(expiresAt),
                      deadline <= nowDate else {
                    continue
                }
                var failed = record
                let displayText = streamPublishDisplayText(record.rawText ?? "")
                failed.status = StreamPublishStatus.failed
                failed.finishedAt = nowString
                failed.failureReason = "media: Timed out waiting for media for: \(displayText)"
                failed.mediaWaitExpiresAt = nil
                ledger[guid] = failed
                expired.append(failed)
            }
            state.streamPublishLedger = ledger
        }
        let replySink = makeReplySink(config)
        for record in expired {
            guard let sender = record.sender, let service = record.service else { continue }
            let displayText = streamPublishDisplayText(record.rawText ?? "")
            try await sendReplyRecording(replySink, recipient: sender, service: service, text: "Publish failed during media: Timed out waiting for media for: \(displayText)")
        }
    }

    private func updateStreamPublishRecord(guid: String, update: (inout StreamPublishRecord) -> Void) throws {
        try mutateStateAndSave { state in
            var ledger = state.streamPublishLedger ?? [:]
            guard var record = ledger[guid] else { return }
            update(&record)
            ledger[guid] = record
            state.streamPublishLedger = ledger
        }
    }

    private func saveStateSnapshot() throws {
        try stores.state.save(stateBox.snapshot())
    }

    @discardableResult
    func mutateStateAndSave<T>(_ update: (inout BridgeState) throws -> T) throws -> T {
        var result: Result<T, Error>?
        let snapshot = stateBox.mutate { state -> BridgeState in
            do {
                result = .success(try update(&state))
            } catch {
                result = .failure(error)
            }
            return state
        }
        try stores.state.save(snapshot)
        return try result!.get()
    }

    private func runCodexCommand(_ command: String, config: BridgeConfig, recipient: String, service: String, anchorKey: String? = nil) async throws -> String {
        let normalized = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "/codex status", "/codex status verbose":
            return await codexStatusCommandText(verbose: normalized == "/codex status verbose", config: config, recipient: recipient, service: service)
        case "/codex open":
            return await codexOpenCommandText(anchorKey: anchorKey)
        case "/codex history":
            return await codexHistoryCommandText(config: config)
        case "/codex automations":
            return codexAutomationRoutesText()
        case "/codex gates":
            return await codexGatesCommandText(verbose: false, config: config, recipient: recipient, service: service)
        case "/codex gates verbose":
            return await codexGatesCommandText(verbose: true, config: config, recipient: recipient, service: service)
        case "/codex trusted-gates":
            let evidence = try await trustedGateEvidence(config: config, recipient: recipient, service: service)
            return formatTrustedGateEvidence(evidence)
        case "/codex trusted-gates runbook":
            return trustedGateRunbookText()
        default:
            return "Use /codex status, /codex status verbose, /codex open, /codex history, /codex automations, /codex gates, /codex gates verbose, /codex trusted-gates, /codex trusted-gates runbook, /codex retry-last-send, or /codex smoke text|attachment|automation|callback|bridge-attach|generated-image|edit-image-check|app-server-callback|mcp-elicitation-callback|app-server|inbound-image-check|outbound-image-check|chrome|browser|computer-use|multithread|reply-anchor|tapback."
        }
    }

    private func codexStatusCommandText(verbose: Bool, config: BridgeConfig, recipient: String, service: String) async -> String {
        let snapshot = await cachedCodexCapabilitiesBestEffort(command: config.codex.command, paths: paths, ttlMs: Int.max, refreshTimeoutMs: 5_000)
        let trustedGateSummary = await trustedGateSummaryTextBestEffort(config: config, recipient: recipient, service: service)
        if verbose {
            return codexStatusText(capabilitySnapshot: snapshot, trustedGateSummary: trustedGateSummary)
        }
        return codexStatusSummaryText(capabilitySnapshot: snapshot, trustedGateSummary: trustedGateSummary)
    }

    /// Unanchored `/codex open` keeps opening the mirrored legacy session;
    /// anchored to a bridge thread it opens that thread's own Codex session.
    private func codexOpenCommandText(anchorKey: String? = nil) async -> String {
        if let anchorKey, let thread = state.thread(forKey: anchorKey) {
            guard let threadId = thread.codexThreadId, !threadId.isEmpty else {
                return "Thread 【\(thread.displayName)】 has no Codex session to open yet."
            }
            do {
                try await openCodexThread(threadId)
                return "Opened Codex thread \(threadId) for 【\(thread.displayName)】."
            } catch {
                return "I found Codex thread \(threadId), but could not open it in Codex.app: \(error)"
            }
        }
        guard let threadId = state.codexSession.sessionId, !threadId.isEmpty else {
            return "There is no active Codex thread to open yet."
        }
        do {
            try await openCodexThread(threadId)
            return "Opened Codex thread \(threadId)."
        } catch {
            return "I found Codex thread \(threadId), but could not open it in Codex.app: \(error)"
        }
    }

    private func codexHistoryCommandText(config: BridgeConfig) async -> String {
        guard let threadId = state.codexSession.sessionId, !threadId.isEmpty else {
            return "There is no active Codex thread history yet."
        }
        do {
            return try await readCodexThreadHistory(command: config.codex.command, threadId: threadId)
        } catch let error as CodexAppServerError {
            return "I could not read Codex thread history: \(error.description)"
        } catch {
            return "I could not read Codex thread history: \(error)"
        }
    }

    private func codexGatesCommandText(verbose: Bool, config: BridgeConfig, recipient: String, service: String) async -> String {
        if verbose {
            return bridgeGateChecklistText(context: bridgeGateChecklistContext(config: config, recipient: recipient, service: service))
        }
        let trustedGateSummary = await trustedGateSummaryTextBestEffort(config: config, recipient: recipient, service: service)
        return bridgeGateMessagesChecklistText(
            context: bridgeGateChecklistContext(config: config, recipient: recipient, service: service),
            trustedGateSummary: trustedGateSummary
        )
    }

    private func bridgeGateChecklistContext(config: BridgeConfig, recipient: String, service: String) -> BridgeGateChecklistContext {
        BridgeGateChecklistContext(
            allowedSender: config.allowedSender,
            service: service,
            hasActiveJob: state.activeJob != nil,
            hasPendingInteractiveCallback: state.pendingInteractiveCallback != nil,
            hasRecentInboundImage: hasUsableRecentMedia(direction: "inbound", recipient: recipient, service: service),
            hasRecentOutboundImage: hasUsableRecentMedia(direction: "outbound", recipient: recipient, service: service),
            activeBridgeSmokeAutomations: activeBridgeSmokeAutomations(in: paths.codexAutomationsDir),
            liveSmokeResults: state.liveSmokeResults ?? []
        )
    }

    private func trustedGateSummaryTextBestEffort(config: BridgeConfig, recipient: String, service: String) async -> String {
        do {
            let evidence = try await trustedGateEvidence(config: config, recipient: recipient, service: service)
            return trustedGateSummaryText(evidence)
        } catch {
            return "unavailable: \(error)"
        }
    }

    private func retryLastOutboundSend(config: BridgeConfig) async throws -> String {
        guard let previous = state.lastOutboundSend else {
            return "There is no outbound send to retry."
        }
        guard previous.retryable else {
            return "The last outbound send is not retryable: \(outboundSendStatusText(previous))"
        }
        let sink = makeReplySink(config)
        switch previous.kind {
        case "text":
            guard let body = previous.body, !body.isEmpty else {
                return "The last text send has no recorded body to retry."
            }
            try await sendReplyRecording(sink, recipient: previous.recipient, service: previous.service, text: body)
        case "attachment":
            guard let artifact = previous.artifact, !artifact.isEmpty else {
                return "The last attachment send has no recorded artifact path to retry."
            }
            try await sendAttachmentRecording(sink, recipient: previous.recipient, service: previous.service, filePath: artifact)
        default:
            return "The last outbound send kind is not retryable: \(previous.kind)."
        }
        return "Retried last outbound send: \(lastOutboundSendStatusText())"
    }

    private func codexAutomationRoutesText() -> String {
        let routes = state.automationRoutes ?? []
        var lines: [String] = []
        if let creation = state.automationCreationStatus {
            let title = creation.name ?? creation.automationId ?? "pending"
            lines.append("Automation creation \(creation.phase): \(title)")
            if let sourceRowId = creation.sourceRowId {
                lines.append("Source row: \(sourceRowId)")
            }
            if let path = creation.createdFilePath {
                lines.append("Created file: \(path)")
            }
            if let routeStatus = creation.routeStatus {
                lines.append("Route status: \(routeStatus)")
            }
            if let sendStatus = creation.confirmationSendStatus {
                lines.append("Confirmation send: \(sendStatus)")
            }
            if let failure = creation.failureText {
                lines.append("Failure: \(failure)")
            }
        }
        let activeSmokeAutomations = activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)
        if !activeSmokeAutomations.isEmpty {
            lines.append("Bridge smoke automations: \(bridgeSmokeAutomationStatusText(activeSmokeAutomations))")
        }
        guard !routes.isEmpty else {
            if !lines.isEmpty { return lines.joined(separator: "\n") }
            return "No Codex automation routes are being bridged to Messages yet."
        }
        if !lines.isEmpty { lines.append("") }
        lines.append("Codex automation routes:")
        let staleAfterMs = ((try? stores.config.load()) ?? nil)?.effectiveAutomationStaleAfterMs ?? BridgeConstants.defaultAutomationStaleAfterMs
        for route in routes.sorted(by: { $0.automationId < $1.automationId }) {
            var line = "- \(route.name) (\(route.automationId)) -> \(route.recipient) via \(route.service); last delivered: \(route.lastDeliveredAt ?? "never")"
            if codexAutomationRouteIsStale(route, staleAfterMs: staleAfterMs, now: now()) {
                line += " ⚠️ stale — no run since \(plainWordsRelativeAge(of: route.lastDeliveredAt ?? route.createdAt))"
            }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    private func codexStatusText(capabilitySnapshot: CodexCapabilitySnapshot? = nil, trustedGateSummary: String? = nil) -> String {
        var lines = [
            "Codex bridge status:",
            "Active backend: codex app-server",
            "Codex thread id: \(state.codexSession.sessionId ?? "none")"
        ]
        if let threadId = state.codexSession.sessionId, !threadId.isEmpty {
            lines.append("Codex thread link: \(codexThreadDeepLink(threadId))")
        }
        lines += [
            "Last prompt: \(state.codexSession.lastPromptAt ?? "none")",
            "Last completed: \(state.codexSession.lastCompletedAt ?? "none")",
            "Last error: \(state.codexSession.lastErrorAt ?? "none")",
            "Session expires at: \(state.codexSession.expiresAt ?? "none")",
            "Active job: \(state.activeJob?.promptPreview ?? "none")",
            "Active job status: \(state.activeJob?.status ?? "none")",
            "Latest Codex progress: \(state.activeJob?.lastObservedSummary ?? "none")",
            "Latest Codex progress at: \(state.activeJob?.lastProgressAt ?? "none")",
            "Active job thread: \(state.activeJob?.codexSessionId ?? state.codexSession.sessionId ?? "none")",
            "Active job turn: \(state.activeJob?.codexTurnId ?? "none")",
            "Repair status: \(repairStatusText())",
            "Active approval: \(activeApprovalStatusText())",
            "Pending interactive callback: \(pendingInteractiveCallbackStatusText())",
            "Last outbound send: \(lastOutboundSendStatusText())",
            "Recent media refs: \(recentMediaRefsStatusText(state.recentMediaRefs ?? []))",
            "Live smoke results: \(liveSmokeResultsStatusText(state.liveSmokeResults ?? []))",
            "Trusted Messages gates: \(trustedGateSummary ?? "unavailable")"
        ]
        if let capabilitySnapshot {
            lines.append(formatCodexCapabilityCacheLine(capabilitySnapshot))
            lines += formatCodexCapabilityLines(capabilitySnapshot.capabilities)
        } else {
            lines.append("Codex capability cache: unavailable or timed out")
        }
        return lines.joined(separator: "\n")
    }

    private func codexStatusSummaryText(capabilitySnapshot: CodexCapabilitySnapshot? = nil, trustedGateSummary: String? = nil) -> String {
        var sections = [
            "Codex bridge status:",
            """
            Active job: \(state.activeJob?.status ?? "none")
            Repair: \(repairStatusText())
            Pending callback: \(pendingInteractiveCallbackStatusText())
            Thread: \(state.codexSession.sessionId ?? "none")
            """,
            """
            Last outbound send: \(lastOutboundSendStatusText())
            Recent media: \(state.recentMediaRefs?.count ?? 0) ref(s)
            """,
            """
            Live smoke: \(liveSmokeResultsStatusText(state.liveSmokeResults ?? []))
            Trusted Messages gates: \(trustedGateSummary ?? "unavailable")
            Bridge smoke automations: \(bridgeSmokeAutomationStatusText(activeBridgeSmokeAutomations(in: paths.codexAutomationsDir)))
            """
        ]
        if let capabilitySnapshot {
            let capabilities = capabilitySnapshot.capabilities
            sections.append("""
            Codex: \(capabilities.version ?? "unknown"); app-server \(capabilities.appServerAvailable ? "yes" : "no"); remote-control \(capabilities.remoteControlAvailable ? "yes" : "no"); thread/read \(capabilities.threadReadAvailable ? "yes" : "no")
            \(formatCodexCapabilityCacheLine(capabilitySnapshot))
            """)
        } else {
            sections.append("Codex capability cache: unavailable or timed out")
        }
        sections.append("Use /codex status verbose for full diagnostics.")
        return sections.joined(separator: "\n\n")
    }

    private func activeApprovalStatusText() -> String {
        switch state.activeJob?.statusKind {
        case .waitingForUser:
            return "waiting for user input"
        case .waitingForPermission:
            return "waiting for macOS permission recovery"
        default:
            return "none"
        }
    }

    /// Prefers the legacy singular batch (pre-fold), then the keyed batches
    /// (as a total across all of them when more than one is pending), since
    /// /status is display-only and should not trigger a fold as a side
    /// effect. The single-batch text ("N item(s)") is preserved verbatim so
    /// existing pinned assertions keep matching; multiple keyed batches
    /// upgrade to a "N queued message(s) in M batch(es)" total.
    private func firstPendingBatchStatusText() -> String {
        if let batch = state.pendingBatch {
            return "\(batch.items.count) item(s)"
        }
        guard let batches = state.pendingBatches, !batches.isEmpty else { return "none" }
        if batches.count == 1 {
            return "\(batches[0].items.count) item(s)"
        }
        let totalItems = batches.reduce(0) { $0 + $1.items.count }
        return "\(totalItems) queued message(s) in \(batches.count) batch(es)"
    }

    private func repairStatusText() -> String {
        var parts: [String] = []
        if state.activeJob != nil {
            parts.append("active job present")
        }
        if let batch = state.lastRecoverablePromptBatch {
            parts.append("recoverable batch rows \(batch.items.map(\.rowId).map(String.init).joined(separator: ","))")
        }
        guard !parts.isEmpty else { return "none" }
        return "\(parts.joined(separator: "; ")); run codexmsgctl-swift repair --dry-run"
    }

    private func pendingInteractiveCallbackStatusText() -> String {
        guard let callback = state.pendingInteractiveCallback else { return "none" }
        var parts = [
            callback.method,
            callback.status,
            "callback \(callback.callbackId)"
        ]
        if let expiresAt = callback.expiresAt {
            parts.append("expires \(expiresAt)")
        }
        if let failure = callback.failureText {
            parts.append("failure \(failure)")
        }
        return parts.joined(separator: "; ")
    }

    private func permissionsCommand(_ parts: [String]) -> String {
        let subcommand = parts.dropFirst().first?.lowercased() ?? "status"
        switch subcommand {
        case "status":
            let config = (try? stores.config.load()) ?? defaultBridgeConfig(paths: paths)
            let broker = config.effectivePermissionBroker
            let status = readPermissionBrokerStatus(paths: paths)
            return """
            Permission broker status:
            Enabled: \(broker.enabled ? "yes" : "no")
            Mode: \(broker.mode)
            Running: \(status?.running == true ? "yes" : "unknown")
            Accessibility trusted: \(status?.accessibilityTrusted == true ? "yes" : "no")
            Last scan: \(status?.lastScanAt ?? "none")
            Last action: \(status?.lastActionAt ?? "none")
            Last update: \(status?.lastSummary ?? "none")
            """
        case "events":
            let events = recentPermissionBrokerEvents(paths: paths, limit: 5)
            guard !events.isEmpty else { return "No permission broker events recorded yet." }
            return "Recent permission broker events:\n" + events.map { event in
                "\(event.timestamp) \(event.kind): \(event.ownerName) \(event.buttonLabel ?? "-") \(event.actionResult)"
            }.joined(separator: "\n")
        case "auto":
            guard parts.count >= 3 else { return "Use /permissions auto on or /permissions auto off." }
            let enabled = parts[2].lowercased() == "on"
            do {
                var config = try stores.config.load()
                var broker = config.effectivePermissionBroker
                broker.enabled = enabled
                config.permissionBroker = broker
                try stores.config.save(config)
                return "Permission broker auto-approval is now \(enabled ? "on" : "off"). Restart the bridge helper if you want the sidecar to pick this up immediately."
            } catch {
                return "I couldn't update permission broker settings: \(error)"
            }
        default:
            return "Use /permissions status, /permissions events, or /permissions auto on|off."
        }
    }

    /// `/new` and `/reset` close a thread so the next prompt starts a fresh
    /// Codex session: an anchored thread wins; otherwise the sole live thread
    /// (preserving the legacy single-session muscle memory); several live
    /// threads close nothing and ask the user to anchor the command.
    private func resetThreadCommand(anchorKey: String?, verb: String) -> String {
        let target: BridgeThread?
        if let anchorKey, let anchored = state.thread(forKey: anchorKey), anchored.closedAt == nil {
            target = anchored
        } else {
            let live = state.liveThreads(now: now())
            if live.count > 1 {
                let names = live.map { "【\($0.displayName)】" }.joined(separator: ", ")
                return "Multiple threads are live: \(names). Reply to one of that thread's messages with \(verb) to pick it."
            }
            target = live.first
        }
        guard let target else {
            return "There is no Codex session to reset. Your next message starts a fresh one."
        }
        if target.activeJob != nil {
            return "A job is currently running in 【\(target.displayName)】. Send /cancel first if you want to stop it and start fresh."
        }
        try? mutateStateAndSave { state in
            state.closeThread(key: target.key, now: now())
        }
        return "Closed 【\(target.displayName)】. Started a fresh Codex session for the next message."
    }

    public func runLocalCommand(_ command: String, anchorKey: String? = nil) -> String {
        let parts = command.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        let verb = parts.first?.lowercased() ?? command
        if verb == "/cancel" {
            return cancelActiveJob(anchorKey: anchorKey)
        }
        if verb == "/new" || verb == "/reset" {
            return resetThreadCommand(anchorKey: anchorKey, verb: verb)
        }
        if verb == "/help" {
            return """
            Local bridge commands:
            /status - show bridge cursor and Codex session status
            /threads - list live threads, their status, and summaries
            /codex status - show Codex thread, active job, and capability status
            /codex open - open the active Codex thread in Codex.app
            /codex history - summarize recent app-server thread history
            /codex automations - list Codex automation result routes bridged to Messages
            /codex gates - list remaining bridge gates and exact smoke commands
            /codex trusted-gates - inspect trusted Messages gate evidence
            /codex retry-last-send - retry the last retryable outbound text or attachment
            /codex smoke text - send a marked text probe and report delivery evidence
            /codex smoke attachment - send a marked image probe and report delivery evidence
            /codex smoke bridge-attach - verify BRIDGE_ATTACH sends media before success text
            /codex smoke generated-image - ask Codex to create and BRIDGE_ATTACH a marked image
            /codex smoke edit-image-check - ask Codex to edit the latest chat image and BRIDGE_ATTACH the result
            /codex smoke multithread - run two tagged probe threads through the registry pipeline
            /codex smoke reply-anchor - verify inline-reply anchoring resolves to the probe thread
            /codex smoke tapback - verify a ❓ tapback on a probe message returns that thread's status
            /codex smoke automation - create an inactive marked automation and route
            /codex smoke callback - create a pending callback and verify the next reply is routed to it
            /codex smoke app-server-callback - start a real app-server requestUserInput callback turn and reply to finish it
            /codex smoke mcp-elicitation-callback - start a real app-server MCP elicitation callback turn and reply to finish it
            /codex smoke app-server - verify a normal app-server turn returns a final marked reply
            /codex smoke inbound-image-check - verify the latest trusted inbound image reaches app-server
            /codex smoke outbound-image-check - send an image, then verify "that image" reaches app-server
            /codex smoke chrome|browser|computer-use - verify delegated capability success or blocker text
            /cancel - stop the active Codex job
            /reset or /new - start a fresh Codex session
            /permissions status - show permission broker status
            /permissions events - show recent broker events
            /permissions auto on|off - enable or disable broker auto-clicking
            /help - show this help

            Other slash commands and capability hints are forwarded to Codex.
            """
        }
        if verb == "/threads" {
            return threadsCommandText()
        }
        if verb == "/codex", parts.dropFirst().first?.lowercased() == "automations" {
            return codexAutomationRoutesText()
        }
        if verb == "/permissions" {
            return permissionsCommand(parts)
        }
        if verb == "/status" {
            return """
            Messages Codex Bridge status:
            Last processed row id: \(state.lastProcessedRowId)
            Last processed guid: \(state.lastProcessedGuid ?? "none")
            Pending batch: \(firstPendingBatchStatusText())
            Active job: \(state.activeJob?.promptPreview ?? "none")
            Active job status: \(state.activeJob?.status ?? "none")
            Active job last update: \(state.activeJob?.lastObservedSummary ?? "none")
            \(runningThreadsStatusText())Repair status: \(repairStatusText())
            Pending interactive callback: \(pendingInteractiveCallbackStatusText())
            Last outbound send: \(lastOutboundSendStatusText())
            Queued next batch: \(firstPendingBatchStatusText())
            Codex session id: \(state.codexSession.sessionId ?? "none")
            Codex thread link: \(state.codexSession.sessionId.map(codexThreadDeepLink) ?? "none")
            Session expires at: \(state.codexSession.expiresAt ?? "none")
            \(threadRegistrySummaryLine())\(automationRoutesStatusSuffix())
            """
        }
        return "Unsupported local command: \(verb)"
    }

    /// `/threads` lists every live thread (running, idle, waiting, failed),
    /// newest activity first, matching the 【name】 tagging voice /cancel and
    /// /reset use for multi-thread disambiguation.
    private func threadsCommandText() -> String {
        let nowDate = now()
        let live = state.liveThreads(now: nowDate)
        guard !live.isEmpty else { return "No threads. Send any prompt to start one." }
        let lines = live.sorted { $0.lastActivityAt > $1.lastActivityAt }.map { thread -> String in
            var parts = ["【\(thread.displayName)】", thread.threadStatus.rawValue]
            if let summary = thread.summary, !summary.isEmpty { parts.append("— \(summary)") }
            if let cwd = thread.cwd { parts.append("(\(URL(fileURLWithPath: cwd).lastPathComponent))") }
            if thread.pinned == true { parts.append("[pinned]") }
            return parts.joined(separator: " ")
        }
        return (["Threads (\(live.count)):"] + lines).joined(separator: "\n")
    }

    /// Extends the single-thread `Active job:` trio /status has always shown
    /// with one line per additional RUNNING thread, tagged 【name】 like
    /// /cancel's disambiguation text. Returns "" (no extra line, no blank
    /// line) when there are 0 or 1 running threads so the existing pinned
    /// /status assertions keep matching byte-for-byte.
    private func runningThreadsStatusText() -> String {
        let running = (state.threads ?? [])
            .filter { $0.activeJob != nil && $0.closedAt == nil }
            .sorted { ($0.activeJob?.startedAt ?? "") < ($1.activeJob?.startedAt ?? "") }
        guard running.count > 1 else { return "" }
        let lines = running.map { thread -> String in
            let job = thread.activeJob
            return "Thread 【\(thread.displayName)】: \(job?.promptPreview ?? "none") - status \(job?.status ?? "none") - \(job?.lastObservedSummary ?? "none")"
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Compact registry summary appended at the end of /status so the
    /// existing line-by-line assertions above it are unaffected regardless
    /// of thread count.
    private func threadRegistrySummaryLine() -> String {
        let live = state.liveThreads(now: now())
        guard !live.isEmpty else { return "Threads: none" }
        let runningCount = state.runningThreadKeys().count
        return "Threads: \(live.count) live (\(runningCount) running)"
    }

    /// One /status line for the automation channel, appended only when
    /// routes exist so the pre-automation /status shape is unchanged.
    private func automationRoutesStatusSuffix() -> String {
        let routes = state.automationRoutes ?? []
        guard !routes.isEmpty else { return "" }
        let staleAfterMs = ((try? stores.config.load()) ?? nil)?.effectiveAutomationStaleAfterMs ?? BridgeConstants.defaultAutomationStaleAfterMs
        let staleCount = routes.filter { codexAutomationRouteIsStale($0, staleAfterMs: staleAfterMs, now: now()) }.count
        return "\nAutomations: \(routes.count) routes (\(staleCount) stale)"
    }

    func startPromptBatch(_ batch: PendingBatch) async throws {
        var batch = batch
        let config = try stores.config.load()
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
        // Routing for unrouted batches: the "/new " escape hatch forces a
        // fresh thread (dispatcher skipped, prefix stripped so the remainder
        // is the prompt and preview); otherwise the opt-in dispatcher may
        // re-target the batch, and when it is disabled or undecided the
        // sticky-continuity default continues the sender's most recent live
        // thread — continuity is the resting behavior; forking is explicit
        // (/new) or dispatcher-decided. Only when nothing is live does the
        // batch open a new slug-named thread.
        var proposedThreadName: String?
        if batch.threadKey == nil {
            if let stripped = strippingNewThreadEscapeHatch(batch) {
                batch = stripped
            } else if let decision = await dispatchRouteIfEnabled(for: batch, config: config) ?? stickyContinuityDecision(for: batch) {
                switch decision.action {
                case .continueThread(let key):
                    batch.threadKey = key
                    if state.runningThreadKeys().contains(key) {
                        // The target thread is mid-job: append the items to
                        // its keyed pending batch (normal order/window
                        // semantics; finalize + drainQueue gating runs it
                        // after the job) and ack once — the Phase 2
                        // queued-steering ack processIncoming could not send
                        // for a batch that was unanchored at that point.
                        requeuePendingBatch(batch, config: config)
                        if let origin = batch.items.first {
                            await sendSteeringQueuedAck(config: config, message: origin, threadKey: key)
                        }
                        return
                    }
                case .newThread(let name):
                    proposedThreadName = name
                }
            }
        }
        let jobStartedAt = now()
        let jobId = UUID().uuidString
        let threadKey = try mutateStateAndSave { state -> String in
            resolveOrCreateThread(for: batch, state: &state, config: config, now: jobStartedAt, proposedName: proposedThreadName)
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
            let request = buildPromptRequest(from: batch, recentMediaRefs: state.recentMediaRefs ?? [])
            _ = state.updateThread(key: threadKey, now: jobStartedAt) { thread in
                thread.activeJob = activeJob
                thread.status = ThreadStatus.running.rawValue
            }
            // Legacy diagnostics: /status and /codex status still render these
            // codexSession fields; syncLegacyMirrors leaves them alone.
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
            try? await sendReplyRecording(
                replySink,
                recipient: batch.handleId,
                service: batch.service,
                text: taggedText(effectiveConfig.effectiveActiveJobAckText, threadKey: threadKey),
                threadKey: threadKey,
                kind: .progress
            )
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

    /// Reuses the batch's routed thread while it is still open; otherwise
    /// creates a fresh thread keyed by a slug of the dispatcher-proposed
    /// name (when present) or the batch preview, seeding the bridge-side
    /// summary the dispatcher digest reads from the batch preview.
    private func resolveOrCreateThread(for batch: PendingBatch, state: inout BridgeState, config: BridgeConfig, now nowDate: Date, proposedName: String? = nil) -> String {
        if let key = batch.threadKey, let existing = state.thread(forKey: key), existing.closedAt == nil {
            return key
        }
        let existingKeys = (state.threads ?? []).map(\.key)
        let trimmedProposedName = proposedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let slugSource = trimmedProposedName.isEmpty ? buildBatchPreview(batch) : trimmedProposedName
        let key = threadKeySlug(from: slugSource, existingKeys: existingKeys)
        let ttlMs = config.codex.effectiveThreadTtlMs
        let thread = BridgeThread(
            key: key,
            displayName: key,
            recipient: batch.handleId,
            service: batch.service,
            cwd: config.codex.cwd,
            summary: buildBatchPreview(batch),
            createdAt: DateCodec.iso(nowDate),
            lastActivityAt: DateCodec.iso(nowDate),
            expiresAt: DateCodec.iso(nowDate.addingTimeInterval(Double(ttlMs) / 1000))
        )
        state.upsertThread(thread)
        // Protect the thread we just created: when every other live thread is
        // pinned or running, it would otherwise be the only evictable candidate.
        state.enforceThreadCap(maxThreads: config.codex.effectiveMaxThreads, now: nowDate, protecting: [key])
        return key
    }

    /// Sticky continuity: an unanchored batch (dispatcher disabled or
    /// undecided) continues the sender's most-recently-active live thread
    /// instead of forking a new one — the pre-aggregator single-session feel,
    /// with the thread's idle TTL bounding how long continuity lasts.
    /// Pinned automation threads are excluded so ordinary chat can never
    /// resume an automation's own Codex session unanchored.
    private func stickyContinuityDecision(for batch: PendingBatch) -> ThreadDispatchDecision? {
        let target = state.liveThreads(now: now())
            .filter { $0.pinned != true && $0.recipient == batch.handleId && $0.service == batch.service }
            .max { $0.lastActivityAt < $1.lastActivityAt }
        guard let target else { return nil }
        logBridgeServiceInfo("Sticky continuity routes an unanchored batch to 【\(target.displayName)】.")
        return ThreadDispatchDecision(action: .continueThread(key: target.key))
    }

    /// "/new <text>" on the first item of an unrouted batch forces a fresh
    /// thread: returns a copy with the prefix stripped (the remainder is the
    /// prompt text and the preview/slug source), or nil when the batch does
    /// not use the escape hatch. Bare "/new" never reaches here — it stays a
    /// local reset command in bridgeLocalCommandName.
    private func strippingNewThreadEscapeHatch(_ batch: PendingBatch) -> PendingBatch? {
        guard let first = batch.items.first else { return nil }
        let text = first.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("/new ") else { return nil }
        let remainder = String(text.dropFirst("/new ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remainder.isEmpty else { return nil }
        var stripped = batch
        stripped.items[0].text = remainder
        return stripped
    }

    /// Phase 3 dispatcher seam: a one-shot Codex call (no session, dispatch
    /// model, short timeout) that routes an unrouted batch onto an existing
    /// live thread or a new one. Returns nil — Phase 1 new-thread behavior —
    /// whenever the dispatcher is disabled (nil `codex.dispatchModel`), the
    /// batch is already routed, it is a smoke/probe batch, no live thread
    /// exists to continue into, or the call/parse fails: the dispatcher can
    /// never block the pipeline.
    func dispatchRouteIfEnabled(for batch: PendingBatch, config: BridgeConfig) async -> ThreadDispatchDecision? {
        guard let dispatchModel = config.codex.effectiveDispatchModel,
              batch.threadKey == nil,
              !batchLooksLikeBridgeSmokeProbe(batch) else {
            return nil
        }
        // Scope the digest to the batch's sender: another recipient's threads
        // are never offered to the model, and (because liveKeys derives from
        // the same filtered list) a stray `continue` decision naming one is
        // rejected by the parser and falls back to a new thread.
        let live = state.liveThreads(now: now()).filter {
            $0.recipient == batch.handleId && $0.service == batch.service
        }
        guard !live.isEmpty else { return nil }
        var dispatchConfig = config
        dispatchConfig.codex.model = dispatchModel
        dispatchConfig.timeoutMs = min(config.timeoutMs, threadDispatchTimeoutCapMs)
        let batchText = batch.items.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let request = PromptRequest(
            promptText: dispatchPrompt(registryDigest: live, batchText: batchText),
            attachments: [],
            threadName: "Route message"
        )
        do {
            let response = try await makeCodex(dispatchConfig).invoke(request, sessionId: nil, onEvent: nil)
            guard let decision = parseThreadDispatchDecision(response.text, liveKeys: Set(live.map(\.key))) else {
                logBridgeServiceInfo("Dispatcher returned no usable decision for an unanchored batch; falling back to a new thread.")
                return nil
            }
            logBridgeServiceInfo("Dispatcher decision for unanchored batch: \(threadDispatchDecisionLogText(decision)).")
            return decision
        } catch {
            logBridgeServiceInfo("Dispatcher call failed (\(error)); falling back to a new thread.")
            return nil
        }
    }

    private func threadDispatchDecisionLogText(_ decision: ThreadDispatchDecision) -> String {
        switch decision.action {
        case .continueThread(let key): return "continue \(key)"
        case .newThread(let name): return "new (\(name ?? "unnamed"))"
        }
    }

    /// Smoke/probe batches are synthetic pipeline probes and must never
    /// spend a dispatcher round-trip. Their threadKey is pre-routed anyway;
    /// this marker check is belt and braces.
    private func batchLooksLikeBridgeSmokeProbe(_ batch: PendingBatch) -> Bool {
        batch.items.contains { $0.text.contains("CODEX_BRIDGE_SMOKE_") }
    }

    /// Re-queues a dispatcher-continued batch behind its RUNNING thread by
    /// appending each item to the thread's keyed pending batch — the same
    /// order/window semantics an anchored text would get — so the existing
    /// finalize + drainQueue gating runs it once the current job finishes.
    private func requeuePendingBatch(_ batch: PendingBatch, config: BridgeConfig) {
        guard let threadKey = batch.threadKey else { return }
        let finalized = stateBox.mutate { state -> [PendingBatch] in
            var finalized: [PendingBatch] = []
            for item in batch.items {
                let messageDate = DateCodec.parse(item.receivedAt) ?? now()
                if let closed = state.appendPendingBatchMessage(item, threadKey: threadKey, batchWindowMs: config.batchWindowMs, messageDate: messageDate) {
                    finalized.append(closed)
                }
            }
            return finalized
        }
        try? saveStateSnapshot()
        for closed in finalized { jobQueue.enqueuePromptBatch(closed) }
    }

    /// Prefixes outbound text with the thread's display name, but only while
    /// more than one thread is live: single-thread replies stay untagged so
    /// behavior is unchanged until concurrency is actually in use.
    private func taggedText(_ text: String, threadKey: String) -> String {
        let live = state.liveThreads(now: now())
        guard live.count > 1, let thread = state.thread(forKey: threadKey) else { return text }
        return "【\(thread.displayName)】 \(text)"
    }

    /// taggedText for callers that resolved a thread key best-effort (for
    /// example from a job id): a nil key sends the text untouched.
    private func taggedTextIfThreadKnown(_ text: String, threadKey: String?) -> String {
        guard let threadKey else { return text }
        return taggedText(text, threadKey: threadKey)
    }

    /// Finds the thread that owns a job; the legacy `state.activeJob` mirror
    /// only exposes the oldest running job, so per-job lookups scan the
    /// registry.
    private func owningThreadKey(forJobId jobId: String) -> String? {
        stateBox.snapshot().threads?.first { $0.activeJob?.jobId == jobId }?.key
    }

    private func setThreadStatus(_ status: ThreadStatus, threadKey: String?) {
        guard let threadKey else { return }
        _ = try? mutateStateAndSave { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.status = status.rawValue
            }
        }
    }

    private func draftCodexAutomationSpec(for batch: PendingBatch, config: BridgeConfig) async -> CodexAutomationSpec? {
        let userText = batch.items.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let request = PromptRequest(
            promptText: codexAutomationSpecDraftPrompt(userText: userText, config: config),
            attachments: [],
            threadName: "Draft automation spec"
        )
        do {
            let response = try await makeCodex(config).invoke(request, sessionId: nil, onEvent: nil)
            return parseCodexAutomationSpec(response.text)
        } catch {
            return nil
        }
    }

    private func createAutomationFromMessagesBatch(_ batch: PendingBatch, config: BridgeConfig, replySink: ReplySink) async throws {
        setAutomationCreationStatus(batch: batch, phase: "drafting")
        do {
            let spec = await draftCodexAutomationSpec(for: batch, config: config)
            setAutomationCreationStatus(batch: batch, phase: "creating", name: spec?.name)
            let automation = try createCodexAutomationIfRequested(batch: batch, config: config, paths: paths, now: now(), spec: spec)
            guard let automation else {
                setAutomationCreationStatus(batch: batch, phase: "failed", failureText: "Request looked like automation creation, but no automation was produced.")
                return
            }
            setAutomationCreationStatus(batch: batch, phase: "created", automationId: automation.id, name: automation.name, createdFilePath: automation.path)
            persistAutomationRoute(automation: automation, batch: batch)
            setAutomationCreationStatus(batch: batch, phase: "routed", automationId: automation.id, name: automation.name, createdFilePath: automation.path, routeStatus: "route persisted")
            try await sendReplyRecording(
                replySink,
                recipient: batch.handleId,
                service: batch.service,
                text: "Created Codex automation: \(automation.name)\nSchedule: \(automation.rrule)"
            )
            setAutomationCreationStatus(batch: batch, phase: "confirmed", automationId: automation.id, name: automation.name, createdFilePath: automation.path, routeStatus: "route persisted", confirmationSendStatus: outboundSendStatusText(state.lastOutboundSend))
        } catch {
            setAutomationCreationStatus(batch: batch, phase: "failed", failureText: String(describing: error))
            throw error
        }
    }

    private func setAutomationCreationStatus(batch: PendingBatch, phase: String, automationId: String? = nil, name: String? = nil, createdFilePath: String? = nil, routeStatus: String? = nil, confirmationSendStatus: String? = nil, failureText: String? = nil) {
        let origin = batch.items.last
        let updatedAt = DateCodec.iso(now())
        try? mutateStateAndSave { state in
            state.applyAutomationCreationStatus(
                origin: origin,
                phase: phase,
                automationId: automationId,
                name: name,
                createdFilePath: createdFilePath,
                routeStatus: routeStatus,
                confirmationSendStatus: confirmationSendStatus,
                failureText: failureText,
                updatedAt: updatedAt
            )
        }
    }

    private func persistAutomationRoute(automation: CreatedCodexAutomation, batch: PendingBatch) {
        let origin = batch.items.last
        let route = CodexAutomationRoute(
            automationId: automation.id,
            name: automation.name,
            recipient: batch.handleId,
            service: batch.service,
            createdFromGuid: origin?.guid,
            createdFromRowId: origin?.rowId,
            createdAt: DateCodec.iso(now())
        )
        try? mutateStateAndSave { state in
            state.upsertAutomationRoute(route)
        }
    }

    /// Startup successor to the single morning-digest backfill (Phase 5):
    /// silently adopt every ACTIVE on-disk automation that has no route yet,
    /// so pre-existing automations are routed without any announcement noise.
    private func backfillExistingAutomationRoutes(config: BridgeConfig) {
        guard let recipient = config.effectiveTrustedSenders.first, !recipient.isEmpty else { return }
        let adopted = (try? adoptOutOfBandAutomationRoutes(
            automationsDir: paths.codexAutomationsDir,
            stores: stores,
            recipient: recipient,
            now: now(),
            applyStateMutation: applyAutomationStateMutation
        )) ?? []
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
            try await sendOutgoingReply(response, replySink: replySink, recipient: batch.handleId, service: batch.service, config: config, request: request, threadKey: threadKey)
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: response, jobId: jobId)
            updateActiveJob(jobId: jobId) { job in
                job.setStatus(.completed)
                job.lastObservedSummary = "Completed."
            }
            _ = try? mutateStateAndSave { state in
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
            _ = try? mutateStateAndSave { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.status = ThreadStatus.failed.rawValue
                }
                var session = state.codexSession
                session.lastErrorAt = DateCodec.iso(now())
                state.codexSession = session
            }
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: error.blockedText ?? error.message, jobId: jobId, forcedStatus: "failed")
            try? await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service, text: taggedText(failureText(error), threadKey: threadKey), threadKey: threadKey)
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
            _ = try? mutateStateAndSave { state in
                state.updateThread(key: threadKey, now: now()) { thread in
                    thread.status = ThreadStatus.failed.rawValue
                }
                var session = state.codexSession
                session.lastErrorAt = DateCodec.iso(now())
                state.codexSession = session
            }
            recordMessagesSmokeFinalResultIfNeeded(request: request, responseText: detail, jobId: jobId, forcedStatus: "failed")
            try? await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service, text: taggedText("I hit an error while working on that:\n\(detail)", threadKey: threadKey), threadKey: threadKey)
        }
        clearActiveJob(jobId: jobId)
    }

    private func markThreadIdle(_ threadKey: String) {
        _ = try? mutateStateAndSave { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.status = ThreadStatus.idle.rawValue
            }
        }
    }

    private func invokeCodexWithRecovery(config: BridgeConfig, request: PromptRequest, jobId: String, threadKey: String, replySink: ReplySink, recipient: String, service: String) async throws -> String {
        let nowDate = now()
        let thread = state.thread(forKey: threadKey)
        let expired = thread.map { $0.isExpired(now: nowDate) || $0.codexThreadId == nil } ?? true
        let sessionId = expired ? nil : thread?.codexThreadId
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
        _ = try? mutateStateAndSave { state in
            state.updateThread(key: threadKey, now: now()) { thread in
                thread.codexThreadId = result.sessionId ?? thread.codexThreadId
                thread.expiresAt = DateCodec.iso(now().addingTimeInterval(Double(ttlMs) / 1000))
            }
        }
        updateActiveJob(jobId: jobId) { job in
            job.codexSessionId = result.sessionId ?? job.codexSessionId
            job.outputPath = result.outputPath
            job.setStatus(.running)
        }
        return result.text
    }

    public func sendOutgoingReply(_ text: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig, request: PromptRequest, threadKey: String? = nil) async throws {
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
    public func sendReplyRecording(_ replySink: ReplySink, recipient: String, service: String, text: String, threadKey: String? = nil, kind: SentMessageKind = .reply) async throws -> String? {
        let attemptId = recordOutboundSendStarted(kind: "text", recipient: recipient, service: service, artifact: nil, body: text)
        do {
            let evidence = try await replySink.sendReply(recipient: recipient, service: service, text: text)
            recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: kind)
            return evidence.dbGuid
        } catch {
            recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
    }

    public func sendAttachmentRecording(_ replySink: ReplySink, recipient: String, service: String, filePath: String, threadKey: String? = nil) async throws {
        let attemptId = recordOutboundSendStarted(kind: "attachment", recipient: recipient, service: service, artifact: filePath)
        do {
            let evidence = try await replySink.sendAttachment(recipient: recipient, service: service, filePath: filePath)
            recordOutboundSendCompleted(attemptId: attemptId, evidence: evidence)
            recordOutboundMediaRef(recipient: recipient, service: service, filePath: filePath, evidence: evidence)
            indexSentMessageGuid(evidence: evidence, threadKey: threadKey, kind: .reply)
        } catch {
            recordOutboundSendFailed(attemptId: attemptId, error: error, retryable: true)
            throw error
        }
    }

    private func indexSentMessageGuid(evidence: OutboundDeliveryEvidence, threadKey: String?, kind: SentMessageKind) {
        if let threadKey, let guid = evidence.dbGuid {
            try? mutateStateAndSave { state in
                state.appendSentMessageRef(SentMessageRef(guid: guid, threadKey: threadKey, sentAt: DateCodec.iso(now()), kind: kind))
            }
        }
    }

    private func recordOutboundSendStarted(kind: String, recipient: String, service: String, artifact: String?, body: String? = nil) -> String {
        let attemptId = UUID().uuidString
        try? mutateStateAndSave { state in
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

    private func recordOutboundSendCompleted(attemptId: String, evidence: OutboundDeliveryEvidence) {
        try? mutateStateAndSave { state in
            guard state.lastOutboundSend?.attemptId == attemptId else { return }
            state.lastOutboundSend?.status = outboundSendCompletedStatus(evidence)
            state.lastOutboundSend?.completedAt = DateCodec.iso(now())
            state.lastOutboundSend?.retryable = false
            state.lastOutboundSend?.evidence = evidence
            state.lastOutboundSend?.error = nil
        }
    }

    private func recordOutboundSendFailed(attemptId: String, error: Error, retryable: Bool) {
        try? mutateStateAndSave { state in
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

    private func recordInboundMediaRefs(_ message: MessageItem) {
        for attachment in message.attachments where attachment.kind == "image" {
            guard let path = attachment.absolutePath else { continue }
            appendRecentMediaRef(RecentMediaRef(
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

    private func recordOutboundMediaRef(recipient: String, service: String, filePath: String, evidence: OutboundDeliveryEvidence) {
        guard imageKindForPath(filePath) == "image" else { return }
        appendRecentMediaRef(RecentMediaRef(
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

    private func appendRecentMediaRef(_ ref: RecentMediaRef) {
        try? mutateStateAndSave { state in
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
        return latestUsableImageRef(for: batch.handleId, service: batch.service, recentMediaRefs: state.recentMediaRefs ?? []) == nil
    }

    private func recoverPreviousImageReferenceIfNeeded(for batch: PendingBatch) async throws {
        guard batch.items.allSatisfy({ $0.attachments.isEmpty }) else { return }
        let text = batch.items.map(\.text).joined(separator: "\n")
        guard promptReferencesPreviousImage(text) else { return }
        guard let latest = latestExistingImageRef(for: batch.handleId, service: batch.service) else { return }
        if appServerSupportedLocalImagePath(latest.path) {
            return
        }
        guard let convertedPath = try await appServerCompatibleImagePath(latest.path) else { return }
        appendRecentMediaRef(RecentMediaRef(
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
        state.recentMediaRefs?.reversed().first { ref in
            ref.handleId == handleId &&
                ref.service == service &&
                ref.kind == "image" &&
                ref.exists &&
                FileManager.default.fileExists(atPath: ref.path)
        }
    }

    private func imageKindForPath(_ path: String) -> String? {
        let imageExtensions = ["png", "jpg", "jpeg", "gif", "heic", "tif", "tiff", "bmp", "webp"]
        return imageExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased()) ? "image" : nil
    }

    private func hasUsableRecentMedia(direction: String, recipient: String, service: String) -> Bool {
        state.recentMediaRefs?.contains(where: { ref in
            ref.direction == direction &&
                ref.handleId == recipient &&
                ref.service == service &&
                ref.kind == "image" &&
                ref.exists &&
                appServerSupportedLocalImagePath(ref.path) &&
                FileManager.default.fileExists(atPath: ref.path)
        }) == true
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
            _ = try? mutateStateAndSave { state in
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
        case .milestone(let text):
            message = text
            immediate = shouldSendMilestone(jobId: jobId, config: config)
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
            try? await self.sendReplyRecording(replySink, recipient: recipient, service: service, text: self.taggedText(message, threadKey: threadKey), threadKey: threadKey, kind: sendKind)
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

    /// Finds a job inside its owning thread; the legacy `state.activeJob`
    /// mirror only exposes the oldest running job, so per-job reads must
    /// scan the registry.
    private func findActiveJob(jobId: String) -> ActiveJob? {
        let snapshot = stateBox.snapshot()
        return (snapshot.threads ?? []).first { $0.activeJob?.jobId == jobId }?.activeJob
    }

    private func shouldSendMilestone(jobId: String, config: BridgeConfig) -> Bool {
        false
    }

    private func updateActiveJob(jobId: String, _ update: (inout ActiveJob) -> Void) {
        try? mutateStateAndSave { state in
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
        try? mutateStateAndSave { state in
            guard let key = state.threads?.first(where: { $0.activeJob?.jobId == jobId })?.key else { return }
            state.updateThread(key: key, now: now()) { thread in
                thread.activeJob = nil
            }
        }
    }

    /// `/cancel` targeting: an anchored running thread wins; otherwise the
    /// sole running thread (legacy behavior); several running threads cancel
    /// nothing and ask the user to anchor a /cancel to the thread they mean.
    private func cancelActiveJob(anchorKey: String? = nil) -> String {
        let running = (state.threads ?? [])
            .filter { $0.activeJob != nil && $0.closedAt == nil }
            .sorted { ($0.activeJob?.startedAt ?? "") < ($1.activeJob?.startedAt ?? "") }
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
            try? mutateStateAndSave { state in
                _ = state.cancelPendingInteractiveCallback(failureText: "Canceled by /cancel from Messages.")
            }
        }
        let transition = (try? mutateStateAndSave { state -> CancelTransition in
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
        }) ?? CancelTransition(message: "I couldn't update bridge state to cancel the job.", processPid: nil, cancelTaskJobId: nil)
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
        try? mutateStateAndSave { state in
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
                try? await sendReplyRecording(
                    makeReplySink(config),
                    recipient: recipient,
                    service: service,
                    text: taggedText("That active job stopped before it could finish, so I cleared it. \(retryHint)", threadKey: key),
                    threadKey: key,
                    kind: .progress
                )
            }
        }
    }

    private func processIsRunning(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }
}

private func interactiveCallbackPrompt(method: String, params: [String: Any]?) -> String {
    if method == "item/tool/requestUserInput" {
        if let questions = params?["questions"] as? [[String: Any]], !questions.isEmpty {
            return questions.map { question in
                let header = question["header"] as? String
                let text = question["question"] as? String ?? question["prompt"] as? String ?? "Codex is asking for input."
                return [header, text].compactMap { $0 }.joined(separator: ": ")
            }.joined(separator: "\n")
        }
        if let prompt = params?["prompt"] as? String, !prompt.isEmpty {
            return prompt
        }
    }
    if method == "mcpServer/elicitation/request" {
        if let message = params?["message"] as? String, !message.isEmpty {
            return message
        }
        if let request = params?["request"] as? [String: Any],
           let message = request["message"] as? String,
           !message.isEmpty {
            return message
        }
    }
    return "Codex is asking for input."
}

private func interactiveCallbackSuccessResponse(method: String, answer: String, params: [String: Any]?) -> [String: Any] {
    if method == "item/tool/requestUserInput" {
        let questionIds = ((params?["questions"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
        let ids = questionIds.isEmpty ? ["response"] : questionIds
        let answers = Dictionary(uniqueKeysWithValues: ids.map { ($0, ["answers": [answer]]) })
        return ["result": ["answers": answers]]
    }
    if method == "mcpServer/elicitation/request" {
        return [
            "result": [
                "action": "accept",
                "content": ["response": answer],
                "_meta": NSNull()
            ]
        ]
    }
    return ["result": [:]]
}

private func interactiveCallbackCancelResponse(method: String, answer: String?, params: [String: Any]?) -> [String: Any] {
    if method == "item/tool/requestUserInput" {
        return ["result": ["answers": [:]]]
    }
    if method == "mcpServer/elicitation/request" {
        return [
            "result": [
                "action": "cancel",
                "content": NSNull(),
                "_meta": NSNull()
            ]
        ]
    }
    return ["result": [:]]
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

public func bridgeLocalCommandName(_ text: String) -> String? {
    let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if ["/codex status", "/codex status verbose", "/codex open", "/codex history", "/codex automations", "/codex gates", "/codex gates verbose", "/codex trusted-gates", "/codex trusted-gates runbook", "/codex retry-last-send"].contains(normalized) || isCodexSmokeCommand(normalized) {
        return "/codex"
    }
    let command = normalized.split(separator: " ").first.map(String.init)
    guard let command, command != "/codex", BridgeConstants.localCommands.contains(command) else { return nil }
    // "/new <text>" is the Phase 3 new-thread escape hatch: it routes as an
    // ordinary prompt batch (startPromptBatch strips the prefix and forces a
    // fresh thread, bypassing the dispatcher). Bare "/new" keeps its legacy
    // reset behavior.
    if command == "/new", normalized != "/new" { return nil }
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
    "multithread",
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

private func shortCommitHash(_ hash: String) -> String {
    String(hash.prefix(7))
}

public func configForPrompt(_ config: BridgeConfig, request: PromptRequest) -> BridgeConfig {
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
public func bridgeContextDigest(state: BridgeState, staleAfterMs: Int, now: Date) -> String? {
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
public func promptTextWithBridgeContext(digest: String?, promptText: String) -> String {
    guard let digest, !digest.isEmpty else { return promptText }
    return "\(digest)\n\n\(promptText)"
}

public func usesLongTaskTimeout(_ promptText: String) -> Bool {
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

public let missingInboundAttachmentDeferWindowSeconds: TimeInterval = 30

public func shouldDeferMessageForMissingAttachments(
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
public let tapbackRethinkPromptText = "The user rejected your previous answer with a thumbs-down. Stop and rethink the approach, then revise."

/// One-line acknowledgment texted (once per batch open) when an anchored
/// message is queued behind a RUNNING thread's current job.
public let steeringQueuedAckText = "(queued — applies when the current step finishes)"

public let emptyTrustedSendersWarningText = "No trusted senders configured: the bridge is running but will ignore all inbound messages until one is added via Trusted Senders or mossctl."

public func shouldWarnEmptyTrustedSenders(config: BridgeConfig) -> Bool {
    config.effectiveTrustedSenders.isEmpty
}

public let pollIdleBackoffThresholdTicks = 30

public func nextPollIntervalMs(currentMs: Int, idleTicks: Int, config: BridgeConfig, hasPendingWork: Bool) -> Int {
    let base = config.pollIntervalMs
    guard config.effectivePollIdleBackoffEnabled, !hasPendingWork, idleTicks > pollIdleBackoffThresholdTicks else {
        return base
    }
    let cap = max(base, config.effectivePollIdleMaxIntervalMs)
    let grown = Double(max(base, currentMs)) * 1.5
    return min(cap, max(base, Int(grown.rounded())))
}

public let streamPublishLedgerTTLSeconds: TimeInterval = 7 * 24 * 60 * 60

public func streamPublishStatusIsTerminal(_ status: String) -> Bool {
    status == StreamPublishStatus.succeeded || status == StreamPublishStatus.failed
}

public func prunedStreamPublishLedger(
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

public func outgoingAttachmentsWereRequested(in promptText: String) -> Bool {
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
