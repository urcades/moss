@testable import BridgeCore
import Foundation

func runAggregatorServiceTests() async throws {
    try await testMessageSourceReadsReplyAndTapbackColumns()
    try testReplayPlanExcludesTapbackRows()
    try await testTextDeliveryEvidenceCapturesGuid()
    try await testAttachmentDeliveryEvidenceCapturesGuid()
    try await testSendReplyRecordingIndexesSentGuidByThread()
    try testPendingBatchesKeyedByThread()
    try testLegacyPendingBatchFoldsIntoKeyedBatches()
    try testAppendAfterDeadlineFinalizesAndReopens()
    try testLegacyFoldParsesTimestampsForMergeDecisions()
    try await testInlineReplyRoutesToReceiptTimeSliceWithQuotedContext()
    try await testUnanchoredPromptCreatesFixedReceiptTimeSlice()
    try await testSliceIdentitySurvivesLegacyKeyCollisionAndReusesUuid()
    try await testCollidingSliceBatchesCanonicalizeBeforeQueueGating()
    try await testReceiptTimeSliceExcludesPinnedAutomationThreads()
    try await testNotesToSelfRoutesToStablePinnedThread()
    try await testConcurrentFirstNotesShareOneDestination()
    try await testFailedNotesToSelfCaptureDoesNotAcknowledgeSuccess()
    try await testSameSliceAtRunningThreadQueuesAndAcksOnce()
    try await testBoundarySplitStartsNewSliceWhileOldSliceRuns()
    try await testDelayedHistoricalMessageResumesAndReclosesSlice()
    try await testInvalidReceiptTimestampFallsBackToProcessingTime()
    try await testStartupCutoverClosesOnlyMismatchedConversationalThreads()
    try await testSingleLiveThreadOmitsTag()
    try await testPinnedAutomationThreadDoesNotForceChatTags()
    try await testRecoverableReplayClearsOnlyItsDestination()
    try await testAnchoredReplyToOtherThreadBypassesPendingCallback()
    try await testCompletedJobStampsSessionDiagnostics()
    try await testTickExpiresIdleThreads()
    try await testCancelWithSingleRunningThreadCancels()
    try await testCancelAmbiguousListsThreads()
    try await testResetAndNewReturnGuidanceWithoutMutatingThreads()
    try await testStatusListsEachRunningThread()
    try await testAnchoredCancelAtIdleThreadDoesNotRedirect()
    try testLegacyKeyedRecoverableStateAndRetiredConfigKeysDecode()
}

/// Phase 6 compatibility: config.json files carrying retired knobs
/// (dispatchModel, maxThreads, maxConcurrentThreads) and state.json files
/// carrying the retired keyed recoverable-batch list must still decode.
/// The 0.8.x keyed list is discarded on fold — the singular field was
/// maintained as its newest-entry mirror and stays authoritative.
func testLegacyKeyedRecoverableStateAndRetiredConfigKeysDecode() throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)

    // Config fixture with the retired knobs still present.
    var configObject = try JSONSerialization.jsonObject(
        with: JSONEncoder().encode(defaultBridgeConfig(paths: paths))
    ) as! [String: Any]
    var codexObject = configObject["codex"] as! [String: Any]
    codexObject["dispatchModel"] = "dispatch-mini"
    codexObject["maxThreads"] = 12
    codexObject["maxConcurrentThreads"] = 1
    configObject["codex"] = codexObject
    try JSONSerialization.data(withJSONObject: configObject).write(to: paths.configPath)
    let config = try stores.config.load()
    try validateConfig(config)
    try expect(config.codex.cwd == defaultBridgeConfig(paths: paths).codex.cwd, "a config with retired knobs still decodes its surviving fields")

    // State fixture with the retired keyed list AND the singular mirror.
    var older = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T10:00:00.000Z", deadlineAt: "2026-07-03T10:00:01.000Z",
        items: [MessageItem.forTesting(rowId: 1, guid: "older-1", text: "older failure")]
    )
    older.threadKey = "docs"
    var newest = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:00:00.000Z", deadlineAt: "2026-07-03T11:00:01.000Z",
        items: [MessageItem.forTesting(rowId: 2, guid: "newest-2", text: "newest failure")]
    )
    newest.threadKey = "blog"
    var seeded = defaultBridgeState()
    seeded.lastRecoverablePromptBatch = newest
    seeded.lastRecoverablePromptBatches = [older, newest]
    var stateObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(seeded)) as! [String: Any]
    try expect(stateObject["lastRecoverablePromptBatches"] != nil, "the fixture actually carries the retired keyed field")
    stateObject["someFutureUnknownField"] = "ignored"
    try JSONSerialization.data(withJSONObject: stateObject).write(to: paths.statePath)

    var state = try stores.state.load()
    try expect(state.lastRecoverablePromptBatches?.count == 2, "an 0.8.x state decodes its keyed list")
    try expect(state.lastRecoverablePromptBatch?.threadKey == "blog", "the singular mirror decodes intact")
    state.setLastRecoverablePromptBatch(state.lastRecoverablePromptBatch)
    try expect(state.lastRecoverablePromptBatches == nil, "any recoverable-slot mutation folds the retired keyed list away")
    try expect(state.lastRecoverablePromptBatch?.threadKey == "blog", "the singular slot survives the fold")
    try stores.state.save(state)
    let reloaded = try stores.state.load()
    try expect(reloaded.lastRecoverablePromptBatches == nil, "the retired keyed list never survives a save")
    try expect(reloaded.lastRecoverablePromptBatch?.threadKey == "blog", "the single slot persists for a later retry")
}

func testAnchoredCancelAtIdleThreadDoesNotRedirect() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var runningThread = BridgeThread.forTesting(key: "running")
    runningThread.activeJob = ActiveJob.forTesting(jobId: "job-running", threadKey: "running")
    runningThread.status = ThreadStatus.running.rawValue
    seeded.upsertThread(runningThread)
    seeded.upsertThread(BridgeThread.forTesting(key: "idle"))
    try stores.state.save(seeded)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorQueueMessageSource(messages: []) },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in AggregatorRecordingCodexBackend(response: "unused", sessionIdToReturn: "sess-unused") },
        now: { fixedNow }
    )
    try await service.initialize()

    let reply = service.runLocalCommand("/cancel", anchorKey: "idle")

    try expect(reply == "No active job is running in 【idle】.", "anchored cancel at an idle thread reports that thread instead of redirecting")
    let after = try stores.state.load()
    try expect(after.thread(forKey: "running")?.activeJob?.jobId == "job-running", "the other thread's running job is untouched")
}

func testTickExpiresIdleThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var stale = BridgeThread.forTesting(key: "stale")
    stale.expiresAt = "2026-07-03T11:00:00.000Z"
    var busy = BridgeThread.forTesting(key: "busy")
    busy.expiresAt = "2026-07-03T11:00:00.000Z"
    busy.activeJob = ActiveJob.forTesting(jobId: "job-busy", threadKey: "busy")
    busy.status = ThreadStatus.running.rawValue
    var pinnedThread = BridgeThread.forTesting(key: "pinned")
    pinnedThread.expiresAt = "2026-07-03T11:00:00.000Z"
    pinnedThread.pinned = true
    for thread in [stale, busy, pinnedThread] { seeded.upsertThread(thread) }
    try stores.state.save(seeded)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try stores.state.load()
    try expect(final.thread(forKey: "stale")?.closedAt != nil, "a tick tombstones an idle unpinned thread whose TTL passed")
    try expect(final.thread(forKey: "busy")?.closedAt == nil, "a thread holding a job survives tick expiry")
    try expect(final.thread(forKey: "pinned")?.closedAt == nil, "a pinned thread survives tick expiry")
}

func testCancelWithSingleRunningThreadCancels() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.activeJob = ActiveJob.forTesting(jobId: "job-blog", threadKey: "blog")
    blog.status = ThreadStatus.running.rawValue
    seeded.upsertThread(blog)
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "cancel-1", text: "/cancel", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let sink = AggregatorCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try stores.state.load()
    try expect(final.thread(forKey: "blog")?.activeJob == nil, "cancel clears the sole running thread's job")
    try expect(final.thread(forKey: "blog")?.threadStatus == .idle, "the canceled thread returns to idle")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("【blog】") == true, "the cancel reply names the thread it canceled")
    try expect(replies.first?.contains("Canceled the active Codex job") == true, "the cancel reply keeps the legacy voice")
}

func testCancelAmbiguousListsThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    for key in ["alpha", "beta"] {
        var thread = BridgeThread.forTesting(key: key)
        thread.activeJob = ActiveJob.forTesting(jobId: "job-\(key)", threadKey: key)
        thread.status = ThreadStatus.running.rawValue
        seeded.upsertThread(thread)
    }
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "cancel-ambiguous", text: "/cancel", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let sink = AggregatorCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try stores.state.load()
    try expect(final.thread(forKey: "alpha")?.activeJob != nil, "an ambiguous cancel leaves the first running job untouched")
    try expect(final.thread(forKey: "beta")?.activeJob != nil, "an ambiguous cancel leaves the second running job untouched")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("Multiple threads are running:") == true, "an ambiguous cancel explains itself instead of guessing")
    try expect(replies.first?.contains("【alpha】") == true, "the ambiguous cancel reply lists the first running thread")
    try expect(replies.first?.contains("【beta】") == true, "the ambiguous cancel reply lists the second running thread")
}

func testResetAndNewReturnGuidanceWithoutMutatingThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "blog"))
    seeded.upsertThread(BridgeThread.forTesting(key: "docs"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "sent-blog", threadKey: "blog", sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "reset-1", text: "/reset",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
            threadOriginatorGuid: "sent-blog"
        ),
        MessageItem(
            rowId: 2, guid: "new-2", text: "/new",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:01.000Z", attachments: []
        )
    ])
    let sink = AggregatorCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try stores.state.load()
    try expect(final.thread(forKey: "blog")?.closedAt == nil, "an anchored /reset does not close its target")
    try expect(final.thread(forKey: "docs")?.closedAt == nil, "/new leaves every existing thread untouched")
    try expect(final.threads?.count == 2, "control guidance never creates a slice task")
    let replies = try await waitForAggregatorReplies(sink, count: 2)
    try expect(replies.allSatisfy { $0.contains("no longer creates or closes a Codex task") }, "both legacy commands explain the fixed-slice model")
    try expect(replies.allSatisfy { $0.contains("describe the separate work naturally") }, "guidance tells the sender how to request separate work")
}

func testInlineReplyRoutesToReceiptTimeSliceWithQuotedContext() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.threads = [BridgeThread(
        key: "blog",
        displayName: "blog",
        recipient: "+15206099095",
        service: "iMessage",
        codexThreadId: "sess-blog",
        createdAt: "2026-07-03T00:00:00.000Z",
        lastActivityAt: "2026-07-03T00:00:00.000Z"
    )]
    seeded.appendSentMessageRef(SentMessageRef(guid: "bridge-sent-1", threadKey: "blog", sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    try stores.state.save(seeded)
    let inbound = MessageItem(
        rowId: 1, guid: "reply-1", text: "continue with the sticky header",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
        threadOriginatorGuid: "bridge-sent-1",
        repliedToText: "The earlier automation or bridge response",
        repliedToIsFromMe: true
    )
    let source = AggregatorQueueMessageSource(messages: [inbound])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "anchored reply done", sessionIdToReturn: "sess-blog-2")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day")?.activeJob == nil
            && state.thread(forKey: "slice-2026-07-03-day")?.codexThreadId == "sess-blog-2"
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "inline reply runs exactly one codex job")
    try expect(invocations.first?.sessionId == nil, "ordinary reply does not resume its anchored legacy thread")
    try expect(invocations.first?.promptText.contains("The earlier automation or bridge response") == true, "inline reply retains quoted target context")
    try expect(final.threads?.count == 2, "inline reply creates the deterministic slice beside the untouched anchor")
    let slice = final.thread(forKey: "slice-2026-07-03-day")
    try expect(slice?.threadStatus == .idle, "slice thread returns to idle after the job completes")
    try expect(slice?.displayName == "July 3 (Day)", "slice gets its exact fixed title")
    try expect(slice?.timeSliceId == "slice-2026-07-03-day", "slice identity is persisted separately from its title")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("anchored reply done") == true, "slice job replies with the codex response")
}

func testUnanchoredPromptCreatesFixedReceiptTimeSlice() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    // A second live thread must already exist for tagging to engage.
    var seeded = defaultBridgeState()
    seeded.threads = [BridgeThread(
        key: "blog",
        displayName: "blog",
        recipient: "+15206099095",
        service: "iMessage",
        codexThreadId: "sess-blog",
        createdAt: "2026-07-03T00:00:00.000Z",
        lastActivityAt: "2026-07-03T00:00:00.000Z"
    )]
    try stores.state.save(seeded)
    let inbound = MessageItem(
        rowId: 1, guid: "plain-1", text: "Fix the sticky header",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
    )
    let source = AggregatorQueueMessageSource(messages: [inbound])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "header fixed", sessionIdToReturn: "sess-new")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day")?.activeJob == nil
            && state.thread(forKey: "slice-2026-07-03-day")?.codexThreadId == "sess-new"
    }
    let slice = final.thread(forKey: "slice-2026-07-03-day")
    try expect(final.threads?.count == 2, "receipt-time routing leaves a legacy conversation untouched and creates the slice")
    try expect(slice?.displayName == "July 3 (Day)", "visible title is the exact Day label")
    try expect(slice?.cwd == config.codex.cwd, "slice snapshots the configured Codex project directory")
    try expect(slice?.expiresAt == "2026-07-03T22:00:00.000Z", "slice expiry is the fixed 6pm New York boundary")
    try expect(backend.invocationsSnapshot().first?.sessionId == nil, "the first slice prompt starts a new Codex task")
    try expect(backend.invocationsSnapshot().first?.threadName == "July 3 (Day)", "slice request enforces the visible title")
    try expect(backend.invocationsSnapshot().first?.threadNamePolicy == .enforce, "slice request opts into enforced naming")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("header fixed") == true, "slice returns the Codex response")
}

func testSliceIdentitySurvivesLegacyKeyCollisionAndReusesUuid() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let deterministicId = "slice-2026-07-03-day"
    var legacyCollision = BridgeThread.forTesting(key: deterministicId)
    legacyCollision.cwd = config.codex.cwd
    legacyCollision.codexThreadId = "legacy-collision-session"
    var seeded = defaultBridgeState()
    seeded.upsertThread(legacyCollision)
    try stores.state.save(seeded)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(
            rowId: 1, guid: "collision-1", text: "first slice turn",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:58:00.000Z", attachments: []
        )],
        [MessageItem(
            rowId: 2, guid: "collision-2", text: "second slice turn",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
        )]
    ])
    let backend = AggregatorRecordingCodexBackend(response: "done", sessionIdToReturn: "sess-slice")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    let first = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day-2")?.activeJob == nil
            && backend.invocationsSnapshot().count == 1
    }
    try expect(first.thread(forKey: deterministicId)?.timeSliceId == nil, "a colliding legacy record is never repurposed as a slice")
    try expect(first.thread(forKey: deterministicId)?.codexThreadId == "legacy-collision-session", "the colliding legacy UUID remains untouched")
    try expect(first.thread(forKey: "slice-2026-07-03-day-2")?.timeSliceId == deterministicId, "the suffixed registry record persists deterministic slice identity")
    try expect(backend.invocationsSnapshot().first?.sessionId == nil, "the new slice does not resume the colliding legacy UUID")

    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2
            && state.thread(forKey: "slice-2026-07-03-day-2")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().last?.sessionId == "sess-slice", "later work finds the slice by timeSliceId and reuses its exact UUID")
}

func testCollidingSliceBatchesCanonicalizeBeforeQueueGating() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let deterministicId = "slice-2026-07-03-day"
    var legacyCollision = BridgeThread.forTesting(key: deterministicId)
    legacyCollision.cwd = config.codex.cwd
    legacyCollision.codexThreadId = "legacy-collision-session"
    var seeded = defaultBridgeState()
    seeded.upsertThread(legacyCollision)
    try stores.state.save(seeded)

    // The second Message finalizes the first batch, then /status finalizes the
    // second one. Both slice batches reach the job queue before lazy creation.
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "queued-collision-1", text: "first queued slice turn",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:00:00.000Z", attachments: []
        ),
        MessageItem(
            rowId: 2, guid: "queued-collision-2", text: "second queued slice turn",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:30:00.000Z", attachments: []
        ),
        MessageItem(
            rowId: 3, guid: "queued-collision-status", text: "/status",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:30:01.000Z", attachments: []
        )
    ])
    let backend = AggregatorRecordingCodexBackend(response: "done", sessionIdToReturn: "sess-slice", gated: true)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    try await waitForAggregatorInvocations(backend, count: 1)
    let running = try stores.state.load()
    try expect(backend.invocationsSnapshot().count == 1, "canonical queue gating starts only the first colliding slice batch")
    try expect(running.thread(forKey: "slice-2026-07-03-day-2")?.activeJob?.promptPreview == "first queued slice turn", "the first batch remains the slice's sole active job")

    backend.release()
    _ = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day-2")?.activeJob == nil
    }
    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2
            && state.thread(forKey: "slice-2026-07-03-day-2")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().last?.sessionId == "sess-slice", "the second pre-creation batch waits and then resumes the first batch's UUID")
}

/// Receipt-time conversation slices never target pinned automation threads.
func testReceiptTimeSliceExcludesPinnedAutomationThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var digest = BridgeThread.forTesting(key: "morning-digest")
    digest.pinned = true
    digest.codexThreadId = "sess-heartbeat"
    seeded.upsertThread(digest)
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "plain-1", text: "Fix the sticky header",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
        )
    ])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "header fixed", sessionIdToReturn: "sess-new")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day") != nil
            && state.thread(forKey: "slice-2026-07-03-day")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().first?.sessionId == nil, "the new thread never resumes the automation's heartbeat session")
    try expect(final.thread(forKey: "morning-digest")?.activeJob == nil, "the pinned automation thread never receives the batch")
    try expect(final.threads?.count == 2, "an unanchored message beside only a pinned thread opens a fresh thread")
}

func testNotesToSelfRoutesToStablePinnedThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let attachmentPath = paths.tmpDir.appendingPathComponent("bog-sketch.txt")
    try Data("bog".utf8).write(to: attachmentPath)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(
            rowId: 1, guid: "note-1", text: "Note to self: bog pattern library",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:58:00.000Z",
            attachments: [AttachmentRef(
                attachmentId: 1, transferName: "bog-sketch.txt", mimeType: "text/plain",
                uti: nil, absolutePath: attachmentPath.path, kind: "other", exists: true
            )]
        )],
        [MessageItem(
            rowId: 2, guid: "note-2", text: "NOTES TO SELF: bogkits",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
        )],
        [MessageItem(
            rowId: 3, guid: "plain-3", text: "Develop the sticky header",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:30.000Z", attachments: []
        )]
    ])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "captured", sessionIdToReturn: "sess-notes")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.runningThreads().isEmpty
    }
    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.runningThreads().isEmpty
    }
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 3 && state.runningThreads().isEmpty
    }

    let notes = final.thread(forKey: "notes-to-self")
    try expect(notes?.displayName == "Notes to Self", "notes use the durable display name")
    try expect(notes?.pinned == true, "notes thread is pinned")
    try expect(notes?.timeSliceId == nil, "notes never become a Day/Night slice")
    try expect(notes?.expiresAt == nil, "notes thread has no expiry")
    try expect(notes?.cwd == config.codex.cwd, "notes use the configured Moss cwd")
    try expect(final.threads?.filter { $0.key == "notes-to-self" }.count == 1, "repeated notes converge on one registry record")
    try expect(backend.invocationsSnapshot()[1].sessionId == "sess-notes", "later notes resume the exact notes UUID")
    try expect(final.thread(forKey: "slice-2026-07-03-day") != nil, "ordinary messages still use the receipt-time Day slice")
    let firstPrompt = backend.invocationsSnapshot()[0].promptText
    try expect(firstPrompt.contains("Note to self: bog pattern library"), "the complete prefixed note is preserved")
    try expect(firstPrompt.contains(attachmentPath.path), "the note preserves its attachment path")
    try expect(sink.repliesSnapshot().prefix(2).allSatisfy { $0 == "Noted." }, "successful notes receive only the exact acknowledgment")
}

func testFailedNotesToSelfCaptureDoesNotAcknowledgeSuccess() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let source = AggregatorQueueMessageSource(messages: [MessageItem(
        rowId: 1, guid: "failed-note-1", text: "Note to self: backend failure",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
    )])
    let sink = AggregatorCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorFailingCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "notes-to-self")?.threadStatus == .failed
            && state.runningThreads().isEmpty
    }
    let replies = sink.repliesSnapshot()
    try expect(final.thread(forKey: "notes-to-self")?.pinned == true, "failed capture keeps the durable destination")
    try expect(!replies.contains("Noted."), "failed capture never acknowledges success")
    try expect(replies.contains { $0.contains("I hit an error while working on that") }, "failed capture uses normal error reporting")
}

func testConcurrentFirstNotesShareOneDestination() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(rowId: 1, guid: "concurrent-note-1", text: "Note to self: first", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:58:00.000Z", attachments: [])],
        [MessageItem(rowId: 2, guid: "concurrent-note-2", text: "Note to self: second", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])]
    ])
    let backend = AggregatorRecordingCodexBackend(response: "captured", sessionIdToReturn: "sess-concurrent-notes", gated: true)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    try await waitForAggregatorInvocations(backend, count: 1)
    _ = try await service.tick()
    try expect(backend.invocationsSnapshot().count == 1, "a second first-note candidate waits behind the reserved destination")
    let running = try stores.state.load()
    try expect(running.threads?.filter { $0.key == "notes-to-self" }.count == 1, "concurrent first notes create one registry record")

    backend.release()
    _ = try await waitForAggregatorState(stores) { $0.runningThreads().isEmpty }
    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.runningThreads().isEmpty
    }
    try expect(backend.invocationsSnapshot().last?.sessionId == "sess-concurrent-notes", "the queued note resumes the first note's UUID")
}

/// A second batch in the same RUNNING slice gets one queued ack and runs after
/// the current turn; a different slice may run concurrently.
func testSameSliceAtRunningThreadQueuesAndAcksOnce() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "slice-2026-07-03-day")
    blog.displayName = "July 3 (Day)"
    blog.timeSliceId = "slice-2026-07-03-day"
    blog.cwd = config.codex.cwd
    blog.expiresAt = "2026-07-03T22:00:00.000Z"
    blog.codexThreadId = "sess-blog"
    seeded.upsertThread(blog)
    // A second live thread so taggedText actually prefixes 【blog】.
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "blog-guid", threadKey: blog.key, sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(
            rowId: 1, guid: "job-1", text: "start the first task",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
            threadOriginatorGuid: "blog-guid"
        )],
        [MessageItem(
            rowId: 2, guid: "steer-2", text: "also update the header",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:01.000Z", attachments: []
        )]
    ])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "task done", sessionIdToReturn: "sess-blog-2", gated: true)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    try await waitForAggregatorInvocations(backend, count: 1)

    _ = try await service.tick()
    let queued = try stores.state.load()
    try expect(queued.thread(forKey: blog.key)?.activeJob != nil, "the running slice job is untouched by the queued batch")
    try expect(queued.pendingBatches?.isEmpty != false, "the finalized follow-up lives in the in-memory job queue while its slice is running")
    let acks = sink.repliesSnapshot().filter { $0.contains(steeringQueuedAckText) }
    try expect(acks.count == 1, "the re-queued batch acks exactly once, got \(acks.count)")
    try expect(acks.first?.contains(steeringQueuedAckText) == true, "the ack describes same-slice queueing")

    // Another tick before release: the finalized batch stays gated behind
    // the running job — no second invocation yet.
    _ = try await service.tick()
    try expect(backend.invocationsSnapshot().count == 1, "no second concurrent job starts while blog is running")

    backend.release()
    _ = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: blog.key)?.activeJob == nil
    }
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.thread(forKey: blog.key)?.activeJob == nil
    }
    let queuedJob = backend.invocationsSnapshot().last
    try expect(queuedJob?.promptText.contains("also update the header") == true, "the queued batch runs after the job finishes and carries the routed text")
    try expect(queuedJob?.sessionId == "sess-blog-2", "the queued batch resumes blog's updated Codex session")
    try expect(final.threads?.count == 2, "no new thread is created by continue-at-running routing")
    try expect(sink.repliesSnapshot().filter { $0.contains(steeringQueuedAckText) }.count == 1, "running the queued batch never re-acks")
    try expect(final.thread(forKey: blog.key)?.summary == "also update the header", "completion of the queued batch refreshes the summary")
}

func testBoundarySplitStartsNewSliceWhileOldSliceRuns() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(
            rowId: 1, guid: "night-1", text: "finish the overnight task",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T09:59:59.000Z", attachments: []
        )],
        [MessageItem(
            rowId: 2, guid: "day-2", text: "start the daytime task",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T10:00:00.000Z", attachments: []
        )]
    ])
    let backend = AggregatorRecordingCodexBackend(response: "done", sessionIdToReturn: "sess-boundary", gated: true)
    let fixedNow = DateCodec.parse("2026-07-03T10:00:01.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()
    try await waitForAggregatorInvocations(backend, count: 1)
    _ = try await service.tick()
    try await waitForAggregatorInvocations(backend, count: 2)

    let overlapping = try stores.state.load()
    let nightKey = "slice-2026-07-02-night"
    let dayKey = "slice-2026-07-03-day"
    try expect(overlapping.thread(forKey: nightKey)?.activeJob != nil, "pre-boundary work keeps running in the Night task")
    try expect(overlapping.thread(forKey: dayKey)?.activeJob != nil, "the first post-boundary Message starts the Day task immediately")
    try expect(backend.invocationsSnapshot().allSatisfy { $0.sessionId == nil }, "both lazily-created boundary tasks start without title discovery or reuse")

    backend.release()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: nightKey)?.activeJob == nil && state.thread(forKey: dayKey)?.activeJob == nil
    }
    try expect(final.thread(forKey: nightKey)?.closedAt != nil, "the historical Night slice closes after its in-flight work finishes")
    try expect(final.thread(forKey: dayKey)?.closedAt == nil, "the current Day slice remains open")
}

func testDelayedHistoricalMessageResumesAndReclosesSlice() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread(
        key: "slice-2026-07-02-night",
        displayName: "July 2 (Night)",
        recipient: "+15206099095",
        service: "iMessage",
        cwd: config.codex.cwd,
        codexThreadId: "sess-historical",
        timeSliceId: "slice-2026-07-02-night",
        createdAt: "2026-07-03T01:00:00.000Z",
        lastActivityAt: "2026-07-03T02:00:00.000Z",
        expiresAt: "2026-07-03T10:00:00.000Z",
        closedAt: "2026-07-03T10:00:00.000Z"
    ))
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [MessageItem(
        rowId: 8, guid: "delayed-8", text: "this arrived late but belongs overnight",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T09:30:00.000Z", attachments: []
    )])
    let backend = AggregatorRecordingCodexBackend(response: "historical done", sessionIdToReturn: "sess-historical")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()

    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-02-night")?.activeJob == nil
            && backend.invocationsSnapshot().count == 1
    }
    try expect(backend.invocationsSnapshot().first?.sessionId == "sess-historical", "delayed work resumes the exact persisted historical UUID")
    try expect(final.thread(forKey: "slice-2026-07-02-night")?.expiresAt == "2026-07-03T10:00:00.000Z", "successful delayed work cannot extend fixed expiry")
    try expect(final.thread(forKey: "slice-2026-07-02-night")?.closedAt != nil, "historical task closes again immediately after completion")
}

func testInvalidReceiptTimestampFallsBackToProcessingTime() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(
            rowId: 3, guid: "invalid-time-3", text: "route me anyway",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "definitely-not-an-iso-date", attachments: []
        ),
        MessageItem(
            rowId: 4, guid: "status-after-invalid-4", text: "/status",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T12:00:00.000Z", attachments: []
        )
    ])
    let backend = AggregatorRecordingCodexBackend(response: "fallback done", sessionIdToReturn: "sess-fallback")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "slice-2026-07-03-day")?.activeJob == nil
            && backend.invocationsSnapshot().count == 1
    }
    let logURL = paths.logsDir.appendingPathComponent("swift-helper.log")
    let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
    try expect(log.contains("invalid receivedAt timestamp"), "invalid receipt timestamps emit a helper warning")
    try expect(log.contains("invalid-time-3"), "timestamp warning identifies the affected Message")
}

func testStartupCutoverClosesOnlyMismatchedConversationalThreads() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    let oldCwd = paths.projectRoot.appendingPathComponent("Codex Misc")
    let mossCwd = paths.projectRoot.appendingPathComponent("Moss")
    try FileManager.default.createDirectory(at: oldCwd, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: mossCwd, withIntermediateDirectories: true)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.codex.cwd = mossCwd.path
    try stores.config.save(config)

    var seeded = defaultBridgeState()
    var oldOpen = BridgeThread.forTesting(key: "old-open")
    oldOpen.cwd = oldCwd.path
    var matching = BridgeThread.forTesting(key: "matching")
    matching.cwd = mossCwd.path
    var pinned = BridgeThread.forTesting(key: "automation")
    pinned.cwd = oldCwd.path
    pinned.pinned = true
    var historical = BridgeThread.forTesting(key: "historical")
    historical.cwd = oldCwd.path
    historical.closedAt = "2026-07-01T00:00:00.000Z"
    var legacyNoCwd = BridgeThread.forTesting(key: "legacy-no-cwd")
    legacyNoCwd.cwd = nil
    for thread in [oldOpen, matching, pinned, historical, legacyNoCwd] { seeded.upsertThread(thread) }
    try stores.state.save(seeded)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    let final = try stores.state.load()
    try expect(final.thread(forKey: "old-open")?.closedAt == DateCodec.iso(fixedNow), "cutover closes an open conversational record bound to the old cwd")
    try expect(final.thread(forKey: "matching")?.closedAt == nil, "cutover keeps an open conversation already bound to configured cwd")
    try expect(final.thread(forKey: "automation")?.closedAt == nil, "cutover leaves pinned automation records untouched")
    try expect(final.thread(forKey: "historical")?.closedAt == "2026-07-01T00:00:00.000Z", "cutover preserves an existing historical tombstone")
    try expect(final.thread(forKey: "legacy-no-cwd")?.closedAt == nil, "cutover does not guess about a legacy record with no saved cwd")
}

func testSingleLiveThreadOmitsTag() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let inbound = MessageItem(
        rowId: 1, guid: "plain-1", text: "Fix the sticky header",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
    )
    let source = AggregatorQueueMessageSource(messages: [inbound])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "header fixed", sessionIdToReturn: "sess-new")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.threads?.isEmpty == false && (state.threads ?? []).allSatisfy { $0.activeJob == nil }
    }
    try expect(final.threads?.count == 1, "single prompt yields a single thread")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first == "header fixed", "sole live thread replies without a 【thread】 tag, identical to pre-thread behavior")
}

/// Regression (v0.9.1): a pinned automation thread is always live, so it
/// must not count toward the "tag conversational replies" threshold — the
/// user's ordinary chat stays untagged even while their morning digest's
/// pinned thread exists alongside it.
func testPinnedAutomationThreadDoesNotForceChatTags() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var digest = BridgeThread.forTesting(key: "morning-digest")
    digest.pinned = true
    digest.codexThreadId = "sess-heartbeat"
    seeded.upsertThread(digest)
    try stores.state.save(seeded)
    let inbound = MessageItem(
        rowId: 1, guid: "plain-1", text: "Fix the sticky header",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
    )
    let source = AggregatorQueueMessageSource(messages: [inbound])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "header fixed", sessionIdToReturn: "sess-new")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    _ = try await waitForAggregatorState(stores) { state in
        (state.threads ?? []).count == 2 && (state.threads ?? []).allSatisfy { $0.activeJob == nil }
    }
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first == "header fixed", "chat reply stays untagged beside a pinned automation thread")
}

func testRecoverableReplayClearsOnlyItsDestination() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.lastProcessedRowId = 42
    seeded.lastRecoverablePromptBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:00:00.000Z", deadlineAt: "2026-07-03T11:00:01.000Z",
        items: [MessageItem.forTesting(rowId: 42, guid: "original-42", text: "original prompt request")]
    )
    var blogBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:58:00.000Z", deadlineAt: "2026-07-03T13:00:00.000Z",
        items: [MessageItem.forTesting(rowId: 30, guid: "blog-30", text: "queued blog work")]
    )
    blogBatch.threadKey = "blog"
    let unroutedBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:58:00.000Z", deadlineAt: "2026-07-03T13:00:00.000Z",
        items: [MessageItem.forTesting(rowId: 31, guid: "unrouted-31", text: "queued unrouted work")]
    )
    seeded.pendingBatches = [blogBatch, unroutedBatch]
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 43, guid: "retry-43", text: "try again", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "replayed", sessionIdToReturn: "sess-replayed")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.lastRecoverablePromptBatch == nil
            && state.threads?.isEmpty == false
            && (state.threads ?? []).allSatisfy { $0.activeJob == nil }
    }
    try expect(backend.invocationsSnapshot().first?.promptText.contains("original prompt request") == true, "try again replays the recoverable batch")
    try expect(final.pendingBatches?.count == 1, "only the recoverable batch's destination is cleared")
    try expect(final.pendingBatches?.first?.threadKey == "blog", "the other destination's pending batch survives the replay")
    try expect(final.pendingBatches?.first?.items.map(\.rowId) == [30], "the surviving batch keeps its messages")
}

func testAnchoredReplyToOtherThreadBypassesPendingCallback() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.activeJob = ActiveJob.forTesting(jobId: "job-blog", threadKey: "blog")
    blog.status = ThreadStatus.running.rawValue
    seeded.upsertThread(blog)
    seeded.upsertThread(BridgeThread.forTesting(key: "docs"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "sent-blog", threadKey: "blog", sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    seeded.appendSentMessageRef(SentMessageRef(guid: "sent-docs", threadKey: "docs", sentAt: "2026-07-03T00:00:02.000Z", kind: .reply))
    seeded.pendingInteractiveCallback = PendingInteractiveCallback(
        callbackId: "cb-blog",
        jobId: "job-blog",
        method: "item/tool/requestUserInput",
        recipient: "+15206099095",
        service: "iMessage",
        prompt: "Choose a test answer",
        createdAt: "2026-07-03T12:00:00.000Z",
        expiresAt: "2026-07-03T13:00:00.000Z",
        status: "pending"
    )
    try stores.state.save(seeded)
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    let anchoredElsewhere = MessageItem(
        rowId: 10, guid: "reply-docs", text: "answer meant for the docs thread",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T12:00:05.000Z", attachments: [],
        threadOriginatorGuid: "sent-docs"
    )
    try expect(!service.shouldRouteToPendingInteractiveCallback(anchoredElsewhere), "a reply anchored to a different thread routes normally instead of answering the callback")

    let anchoredToOwner = MessageItem(
        rowId: 11, guid: "reply-blog", text: "answer for the callback's own thread",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T12:00:06.000Z", attachments: [],
        threadOriginatorGuid: "sent-blog"
    )
    try expect(service.shouldRouteToPendingInteractiveCallback(anchoredToOwner), "a reply anchored to the callback's owning thread still answers it")

    let unanchored = MessageItem(
        rowId: 12, guid: "reply-plain", text: "plain answer",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T12:00:07.000Z", attachments: []
    )
    try expect(service.shouldRouteToPendingInteractiveCallback(unanchored), "an unanchored reply still answers the pending callback")

    // Fallback: when the callback's job cannot be resolved to a thread, an
    // anchored reply is still routed to the callback.
    var ghostSeeded = seeded
    ghostSeeded.pendingInteractiveCallback?.jobId = "job-ghost"
    try stores.state.save(ghostSeeded)
    let ghostService = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in AggregatorCapturingReplySink() },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await ghostService.initialize()
    try expect(ghostService.shouldRouteToPendingInteractiveCallback(anchoredElsewhere), "an unresolvable callback job falls back to routing-to-callback")
}

func testCompletedJobStampsSessionDiagnostics() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    let inbound = MessageItem(
        rowId: 1, guid: "diag-1", text: "Stamp the diagnostics",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: []
    )
    let source = AggregatorQueueMessageSource(messages: [inbound])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "stamped", sessionIdToReturn: "sess-diag")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.codexSession.lastCompletedAt != nil && (state.threads ?? []).allSatisfy { $0.activeJob == nil }
    }
    try expect(final.codexSession.lastPromptAt == DateCodec.iso(fixedNow), "startPromptBatch stamps codexSession.lastPromptAt for /status diagnostics")
    try expect(final.codexSession.lastCompletedAt == DateCodec.iso(fixedNow), "job success stamps codexSession.lastCompletedAt")
    try expect(final.codexSession.lastErrorAt == nil, "job success clears codexSession.lastErrorAt")
}

func testStatusListsEachRunningThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    for key in ["alpha", "beta"] {
        var thread = BridgeThread.forTesting(key: key)
        thread.activeJob = ActiveJob.forTesting(jobId: "job-\(key)", threadKey: key)
        thread.status = ThreadStatus.running.rawValue
        seeded.upsertThread(thread)
    }
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "status-multi", text: "/status", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let sink = AggregatorCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()
    _ = try await service.tick()
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    let text = try expectReplyText(replies.first)
    try expect(text.contains("Messages Codex Bridge status:"), "the /status reply keeps the legacy header")
    try expect(text.contains("【alpha】"), "the /status reply lists the first running thread")
    try expect(text.contains("【beta】"), "the /status reply lists the second running thread")
    try expect(text.contains("Threads: 2 live (2 running)"), "the /status reply appends the compact registry summary")

    // Single-running-thread case: legacy shape is unchanged, no per-thread lines appended.
    let singlePaths = testPaths()
    try ensureRuntimeDirectories(singlePaths)
    let singleStores = RuntimeStores(paths: singlePaths)
    var singleConfig = defaultBridgeConfig(paths: singlePaths)
    singleConfig.allowedSender = "+15206099095"
    try singleStores.config.save(singleConfig)
    var singleSeeded = defaultBridgeState()
    var solo = BridgeThread.forTesting(key: "solo")
    solo.activeJob = ActiveJob.forTesting(jobId: "job-solo", threadKey: "solo")
    solo.status = ThreadStatus.running.rawValue
    singleSeeded.upsertThread(solo)
    try singleStores.state.save(singleSeeded)
    let singleSource = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "status-single", text: "/status", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let singleSink = AggregatorCapturingReplySink()
    let singleService = BridgeService(
        paths: singlePaths,
        stores: singleStores,
        makeSource: { _ in singleSource },
        makeReplySink: { _ in singleSink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await singleService.initialize()
    _ = try await singleService.tick()
    let singleReplies = try await waitForAggregatorReplies(singleSink, count: 1)
    let singleText = try expectReplyText(singleReplies.first)
    try expect(singleText.contains("Active job: test"), "single-running-thread /status keeps the legacy Active job line")
    try expect(!singleText.contains("Thread 【solo】:"), "single-running-thread /status does not append a redundant per-thread line")
    try expect(singleText.contains("Threads: 1 live (1 running)"), "single-running-thread /status still appends the compact registry summary")
}

private func waitForAggregatorState(
    _ stores: RuntimeStores,
    timeout: TimeInterval = 10,
    file: StaticString = #fileID,
    line: UInt = #line,
    condition: (BridgeState) -> Bool
) async throws -> BridgeState {
    let deadline = Date().addingTimeInterval(timeout)
    var latest = try stores.state.load()
    while Date() < deadline {
        latest = try stores.state.load()
        if condition(latest) { return latest }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let threadSummary = (latest.threads ?? []).map {
        "\($0.key){slice=\($0.timeSliceId ?? "nil"),job=\($0.activeJob?.jobId ?? "nil"),closed=\($0.closedAt ?? "nil")}"
    }.joined(separator: ", ")
    throw TestFailure(description: "Timed out waiting for bridge state condition at \(file):\(line); threads=[\(threadSummary)]")
}

private func waitForAggregatorReplies(_ sink: AggregatorCapturingReplySink, count: Int, timeout: TimeInterval = 10) async throws -> [String] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let replies = sink.repliesSnapshot()
        if replies.count >= count { return replies }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for \(count) captured replies; have \(sink.repliesSnapshot())")
}

private func expectReplyText(_ reply: String?) throws -> String {
    guard let reply else { throw TestFailure(description: "Expected a captured reply but found none") }
    return reply
}

private func waitForAggregatorInvocations(_ backend: AggregatorRecordingCodexBackend, count: Int, timeout: TimeInterval = 10) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if backend.invocationsSnapshot().count >= count { return }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for \(count) backend invocations; have \(backend.invocationsSnapshot().count)")
}

func testPendingBatchesKeyedByThread() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let m1 = MessageItem.forTesting(rowId: 1, guid: "g1", text: "anchored msg")
    let m2 = MessageItem.forTesting(rowId: 2, guid: "g2", text: "unrouted msg")
    var finalized = state.appendPendingBatchMessage(m1, threadKey: "blog", batchWindowMs: 11_000, messageDate: base)
    try expect(finalized == nil, "first message opens a batch")
    finalized = state.appendPendingBatchMessage(m2, threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    try expect(finalized == nil, "different destination opens a second batch, does not finalize the first")
    try expect(state.pendingBatches?.count == 2, "two concurrent destination batches")
    let expired = state.finalizeExpiredPendingBatches(now: base.addingTimeInterval(12))
    try expect(expired.count == 2, "past-deadline batches finalize")
    try expect(state.pendingBatches?.isEmpty != false, "finalized batches leave the pending set")
}

func testLegacyPendingBatchFoldsIntoKeyedBatches() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let legacyItem = MessageItem.forTesting(rowId: 5, guid: "legacy-5", text: "old message")
    state.pendingBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:59:50.000Z", deadlineAt: "2026-07-03T12:00:01.000Z",
        items: [legacyItem]
    )
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: base)
    try expect(state.pendingBatch == nil, "legacy singular batch is folded at migration")
    let m = MessageItem.forTesting(rowId: 6, guid: "g6", text: "new message")
    _ = state.appendPendingBatchMessage(m, threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    try expect(state.pendingBatches?.count == 1, "legacy batch and new message share the unrouted destination batch")
    try expect(state.pendingBatches?.first?.items.map(\.guid) == ["legacy-5", "g6"], "legacy items precede new ones")
}

func testMessageSourceReadsReplyAndTapbackColumns() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)

    try runSQLite(db, """
    INSERT INTO handle (ROWID, id, service)
    VALUES (1, '+15206099095', 'iMessage');
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id)
    VALUES (10, 'guid-10', 'plain message', 0, 1000000009, 'iMessage', 1);
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, thread_originator_guid)
    VALUES (11, 'guid-11', 'continue with the sticky header', 0, 1000000010, 'iMessage', 1, 'bridge-sent-1');
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_guid, associated_message_type, associated_message_emoji)
    VALUES (12, 'guid-12', '', 0, 1000000011, 'iMessage', 1, 'p:0/bridge-sent-1', 2006, '🕊️');
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_type)
    VALUES (13, 'guid-13', 'normal message with explicit zero type', 0, 1000000012, 'iMessage', 1, 0);
    """)

    let source = SQLiteMessageSource(dbPath: db.path, trustedSenders: ["+15206099095"])
    let messages = try await source.fetchNewMessages(afterRowId: 0)

    try expect(messages.count == 4, "plain, reply, tapback, and zero-type rows all come back (tapback despite empty text)")
    try expect(messages.first { $0.guid == "guid-13" }?.associatedMessageType == nil, "associated_message_type 0 (real chat.db default) normalizes to nil so normal messages are never treated as tapbacks")
    let reply = messages.first { $0.guid == "guid-11" }
    try expect(reply?.threadOriginatorGuid == "bridge-sent-1", "inline reply carries its originator guid")
    let tapback = messages.first { $0.guid == "guid-12" }
    try expect(tapback?.associatedMessageType == 2006, "custom emoji tapback type is read")
    try expect(tapback?.associatedMessageEmoji == "🕊️", "custom tapback emoji is read")
    try expect(normalizedAssociatedMessageGuid(tapback?.associatedMessageGuid) == "bridge-sent-1", "p:0/ prefix is stripped")
    try expect(messages.first { $0.guid == "guid-10" }?.threadOriginatorGuid == nil, "plain message has no originator")
}

func testReplayPlanExcludesTapbackRows() throws {
    var tapback = MessageItem(
        rowId: 20,
        guid: "tapback-20",
        text: "",
        handleId: "+15206099095",
        service: "iMessage",
        receivedAt: "2026-07-03T12:00:00.000Z",
        attachments: []
    )
    tapback.associatedMessageType = 2001
    tapback.associatedMessageGuid = "p:0/bridge-sent-1"
    let normal = MessageItem(
        rowId: 21,
        guid: "normal-21",
        text: "please continue",
        handleId: "+15206099095",
        service: "iMessage",
        receivedAt: "2026-07-03T12:00:01.000Z",
        attachments: []
    )
    let plan = buildMissedMessageReplayPlan(recoverableBatch: nil, missedMessages: [tapback, normal], maxMissedRows: 10)
    try expect(plan.replayRows == [21], "replay plans never stage tapback rows as prompt material")
}

func testAppendAfterDeadlineFinalizesAndReopens() throws {
    var state = defaultBridgeState()
    let base = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    _ = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 1, guid: "g1", text: "first"), threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    let finalized = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 2, guid: "g2", text: "late"), threadKey: nil, batchWindowMs: 11_000, messageDate: base.addingTimeInterval(12))
    try expect(finalized?.items.map(\.guid) == ["g1"], "append past the deadline finalizes the old batch")
    try expect(state.pendingBatches?.count == 1, "and opens a fresh batch for the late message")
    try expect(state.pendingBatches?.first?.items.map(\.guid) == ["g2"], "fresh batch holds only the late message")
}

func testLegacyFoldParsesTimestampsForMergeDecisions() throws {
    var state = defaultBridgeState()
    // Keyed batch whose deadline has fractional seconds: 12:00:01.999Z.
    let base = DateCodec.parse("2026-07-03T12:00:00.999Z")!
    _ = state.appendPendingBatchMessage(MessageItem.forTesting(rowId: 1, guid: "g1", text: "current"), threadKey: nil, batchWindowMs: 1_000, messageDate: base)
    let fractionalDeadline = state.pendingBatches?.first?.deadlineAt ?? ""
    // Legacy batch with non-fractional stamps: its deadline is 0.999s EARLIER
    // in real time but lexicographically "greater" ('Z' > '.'). Earlier start.
    state.pendingBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:59:00Z", deadlineAt: "2026-07-03T12:00:01Z",
        items: [MessageItem.forTesting(rowId: 0, guid: "legacy-0", text: "older")]
    )
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: base)
    let batches = state.finalizeAllPendingBatches()
    try expect(batches.count == 1, "legacy folds into the matching unrouted batch")
    try expect(batches.first?.items.map(\.guid) == ["legacy-0", "g1"], "legacy items precede current ones")
    try expect(batches.first?.deadlineAt == fractionalDeadline, "parsed comparison keeps the truly-later deadline despite lexicographic order")
    try expect(batches.first?.startedAt == "2026-07-03T11:59:00Z", "earlier legacy startedAt wins")
}

func testTextDeliveryEvidenceCapturesGuid() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)
    try runSQLite(db, """
    INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered, date, service, handle_id)
    VALUES (50, 'bridge-sent-guid-50', 'the reply text', 1, 0, 0, 1000000050, 'iMessage', 1);
    """)
    let evidence = try await messagesTextDeliveryEvidence(messagesDbPath: db.path, afterRowId: 0, text: "the reply text")
    try expect(evidence.dbRowId == 50, "row id still captured")
    try expect(evidence.dbGuid == "bridge-sent-guid-50", "outgoing message guid captured for the sent-message index")
}

func testAttachmentDeliveryEvidenceCapturesGuid() async throws {
    let paths = testPaths()
    let db = try makeSmokeMessagesDb(paths: paths)
    let file = paths.tmpDir.appendingPathComponent("guid-probe.txt")
    try FileManager.default.createDirectory(at: paths.tmpDir, withIntermediateDirectories: true)
    try Data("probe".utf8).write(to: file)
    let script = paths.tmpDir.appendingPathComponent("fake-guid-osascript.sh")
    try Data("""
    #!/bin/sh
    /usr/bin/sqlite3 "\(db.path)" "INSERT INTO message (ROWID, guid, text, is_from_me, error, date_delivered) VALUES (70, 'bridge-sent-attachment-guid-70', '', 1, 0, 0); INSERT INTO attachment (ROWID, transfer_name, transfer_state) VALUES (15, 'guid-probe.txt', 5); INSERT INTO message_attachment_join (message_id, attachment_id) VALUES (70, 15);"
    exit 0
    """.utf8).write(to: script)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    let sink = AppleMessagesReplySink(
        osascriptCommand: script.path,
        messagesDbPath: db.path,
        attachmentVerificationTimeoutMs: 1_000
    )

    let evidence = try await sink.sendAttachment(recipient: "+1", service: "iMessage", filePath: file.path)

    try expect(evidence.dbRowId == 70, "attachment row id still captured")
    try expect(evidence.dbGuid == "bridge-sent-attachment-guid-70", "outgoing attachment message guid captured for the sent-message index")
}

func testSendReplyRecordingIndexesSentGuidByThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    let sink = AggregatorCannedReplySink(
        textEvidence: OutboundDeliveryEvidence(transport: "fake", dbRowId: 99, detail: "ok", dbGuid: "bridge-sent-guid-99"),
        attachmentEvidence: OutboundDeliveryEvidence(transport: "fake", dbRowId: 100, detail: "ok", dbGuid: "bridge-sent-guid-100")
    )
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in AggregatorEmptyMessageSource() },
        makeReplySink: { _ in sink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() }
    )
    try await service.initialize()

    try await service.sendReplyRecording(sink, recipient: "+15206099095", service: "iMessage", text: "hello", threadKey: "blog", kind: .reply)
    sink.setNextGuid("bridge-sent-guid-unindexed")
    try await service.sendReplyRecording(sink, recipient: "+15206099095", service: "iMessage", text: "hello again")

    let persisted = try stores.state.load()
    try expect(persisted.threadKey(forSentGuid: "bridge-sent-guid-99") == "blog", "sending with a threadKey indexes the bridge-sent guid under that thread")
    try expect(persisted.threadKey(forSentGuid: "bridge-sent-guid-unindexed") == nil, "sending without a threadKey does not index the guid")
}

private final class AggregatorEmptyMessageSource: MessageSource {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

private final class AggregatorQueueMessageSource: MessageSource {
    private var messages: [MessageItem]

    init(messages: [MessageItem]) {
        self.messages = messages
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        let result = messages.filter { $0.rowId > afterRowId }
        messages.removeAll()
        return result
    }
}

/// Returns one stage of messages per fetch so a test can interleave ticks
/// with state assertions between inbound messages.
private final class AggregatorStagedMessageSource: MessageSource {
    private var stages: [[MessageItem]]

    init(stages: [[MessageItem]]) {
        self.stages = stages
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        guard !stages.isEmpty else { return [] }
        return stages.removeFirst().filter { $0.rowId > afterRowId }
    }
}

private final class AggregatorCapturingReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String] = []

    func repliesSnapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func record(_ text: String) {
        lock.lock()
        replies.append(text)
        lock.unlock()
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        record(text)
        return OutboundDeliveryEvidence(transport: "test", detail: "captured text reply")
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        record("attachment:\(filePath)")
        return OutboundDeliveryEvidence(transport: "test", detail: "captured attachment")
    }
}

/// Records every invocation (sessionId + prompt) and, when gated, holds the
/// turn open until `release()` so tests can observe concurrent-job gating.
private final class AggregatorRecordingCodexBackend: CodexBackend, @unchecked Sendable {
    struct Invocation {
        var sessionId: String?
        var promptText: String
        var threadName: String?
        var threadNamePolicy: ThreadNamePolicy
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []
    private var released: Bool
    private let response: String
    private let sessionIdToReturn: String

    init(response: String, sessionIdToReturn: String, gated: Bool = false) {
        self.response = response
        self.sessionIdToReturn = sessionIdToReturn
        self.released = !gated
    }

    func invocationsSnapshot() -> [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }

    private func isReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    private func record(_ invocation: Invocation) {
        lock.lock()
        invocations.append(invocation)
        lock.unlock()
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        record(Invocation(
            sessionId: sessionId,
            promptText: request.promptText,
            threadName: request.threadName,
            threadNamePolicy: request.threadNamePolicy
        ))
        while !isReleased() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return CodexResponse(text: response, sessionId: sessionIdToReturn, stdout: "", stderr: "", args: [], outputPath: "")
    }
}

private final class AggregatorUnusedCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: "thread-aggregator", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

private final class AggregatorFailingCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        throw NSError(domain: "NotesToSelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "capture failed"])
    }
}

private final class AggregatorCannedReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var textEvidence: OutboundDeliveryEvidence
    private var attachmentEvidence: OutboundDeliveryEvidence

    init(textEvidence: OutboundDeliveryEvidence, attachmentEvidence: OutboundDeliveryEvidence) {
        self.textEvidence = textEvidence
        self.attachmentEvidence = attachmentEvidence
    }

    func setNextGuid(_ guid: String) {
        lock.lock()
        textEvidence.dbGuid = guid
        lock.unlock()
    }

    private func currentTextEvidence() -> OutboundDeliveryEvidence {
        lock.lock()
        defer { lock.unlock() }
        return textEvidence
    }

    private func currentAttachmentEvidence() -> OutboundDeliveryEvidence {
        lock.lock()
        defer { lock.unlock() }
        return attachmentEvidence
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        currentTextEvidence()
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        currentAttachmentEvidence()
    }
}
