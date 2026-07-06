import BridgeCore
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
    try await testInlineReplyRoutesToAnchoredThread()
    try await testUnanchoredPromptSticksToLiveThread()
    try await testStickyContinuityExcludesPinnedAutomationThreads()
    try await testStickyContinueAtRunningThreadQueuesAndAcksOnce()
    try await testSingleLiveThreadOmitsTag()
    try await testConcurrentThreadsRespectCap()
    try await testRecoverableReplayClearsOnlyItsDestination()
    try await testAnchoredReplyToOtherThreadBypassesPendingCallback()
    try await testCompletedJobStampsSessionDiagnostics()
    try await testTickExpiresIdleThreads()
    try await testCancelWithSingleRunningThreadCancels()
    try await testCancelAmbiguousListsThreads()
    try await testAnchoredResetClosesOnlyThatThread()
    try await testRecoverableSlotsKeyedByDestination()
    try testRecoverableSlotsMergeUnion()
    try await testThreadsCommandListsRegistry()
    try await testStatusListsEachRunningThread()
    try await testAnchoredCancelAtIdleThreadDoesNotRedirect()
    try testRemoveRecoverablePromptBatchPreservesOtherDestinations()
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

func testRemoveRecoverablePromptBatchPreservesOtherDestinations() throws {
    var state = defaultBridgeState()
    var blogBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:00:00.000Z", deadlineAt: "2026-07-03T11:00:11.000Z",
        items: [MessageItem.forTesting(rowId: 1, guid: "b1", text: "blog work")]
    )
    blogBatch.threadKey = "blog"
    var docsBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:30:00.000Z", deadlineAt: "2026-07-03T11:30:11.000Z",
        items: [MessageItem.forTesting(rowId: 2, guid: "d1", text: "docs work")]
    )
    docsBatch.threadKey = "docs"
    state.setLastRecoverablePromptBatch(blogBatch)
    state.setLastRecoverablePromptBatch(docsBatch)

    state.removeRecoverablePromptBatch(matching: docsBatch)

    try expect(state.lastRecoverablePromptBatches?.count == 1, "only the matching destination's slot is removed")
    try expect(state.lastRecoverablePromptBatches?.first?.threadKey == "blog", "the other destination's slot survives")
    try expect(state.lastRecoverablePromptBatch?.threadKey == "blog", "the legacy mirror re-points at the newest survivor")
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

func testAnchoredResetClosesOnlyThatThread() async throws {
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
    try expect(final.thread(forKey: "blog")?.closedAt != nil, "an anchored /reset closes the anchored thread")
    try expect(final.thread(forKey: "docs")?.closedAt == nil, "the other live thread is untouched by an anchored /reset")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("【blog】") == true, "the reset confirmation names the closed thread")
    try expect(replies.first?.contains("Started a fresh Codex session for the next message.") == true, "the reset confirmation keeps the legacy voice")
}

func testRecoverableSlotsKeyedByDestination() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.lastProcessedRowId = 45
    seeded.upsertThread(BridgeThread.forTesting(key: "blog"))
    seeded.upsertThread(BridgeThread.forTesting(key: "docs"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "sent-blog", threadKey: "blog", sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    var blogBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:00:00.000Z", deadlineAt: "2026-07-03T11:00:01.000Z",
        items: [MessageItem.forTesting(rowId: 40, guid: "blog-40", text: "blog failure prompt")]
    )
    blogBatch.threadKey = "blog"
    var docsBatch = PendingBatch(
        handleId: "+15206099095", service: "iMessage",
        startedAt: "2026-07-03T11:30:00.000Z", deadlineAt: "2026-07-03T11:30:01.000Z",
        items: [MessageItem.forTesting(rowId: 41, guid: "docs-41", text: "docs failure prompt")]
    )
    docsBatch.threadKey = "docs"
    seeded.lastRecoverablePromptBatches = [blogBatch, docsBatch]
    seeded.lastRecoverablePromptBatch = docsBatch
    try stores.state.save(seeded)
    let source = AggregatorStagedMessageSource(stages: [
        [MessageItem(
            rowId: 50, guid: "retry-blog", text: "try again",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
            threadOriginatorGuid: "sent-blog"
        )],
        [MessageItem(
            rowId: 51, guid: "retry-plain", text: "try again",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-07-03T11:59:30.000Z", attachments: []
        )]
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
    let afterAnchored = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: "blog")?.activeJob == nil
    }
    let firstInvocation = backend.invocationsSnapshot().first
    // The docs batch is the most recent, so replaying blog proves the anchor
    // picked the destination rather than falling back to recency.
    try expect(firstInvocation?.promptText.contains("blog failure prompt") == true, "an anchored try-again replays its own thread's batch")
    try expect(firstInvocation?.promptText.contains("docs failure prompt") == false, "an anchored try-again does not consume the newer destination's batch")
    try expect(afterAnchored.lastRecoverablePromptBatch?.threadKey == "docs", "the mirror still advertises the remaining destination's batch")

    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.thread(forKey: "docs")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().last?.promptText.contains("docs failure prompt") == true, "an unanchored try-again replays the most recent remaining batch")
    try expect(final.lastRecoverablePromptBatch == nil, "consuming the last batch clears the mirrored slot")
}

func testRecoverableSlotsMergeUnion() throws {
    func makeBatch(_ threadKey: String?, startedAt: String, rowId: Int64) -> PendingBatch {
        var batch = PendingBatch(
            handleId: "+15206099095", service: "iMessage",
            startedAt: startedAt, deadlineAt: startedAt,
            items: [MessageItem.forTesting(rowId: rowId, guid: "g\(rowId)", text: "t\(rowId)")]
        )
        batch.threadKey = threadKey
        return batch
    }
    let staleBlog = makeBatch("blog", startedAt: "2026-07-03T09:00:00.000Z", rowId: 1)
    let freshBlog = makeBatch("blog", startedAt: "2026-07-03T10:00:00.000Z", rowId: 2)
    let docs = makeBatch("docs", startedAt: "2026-07-03T11:00:00.000Z", rowId: 3)
    let merged = mergeRecoverablePromptBatchesForTesting(incoming: [freshBlog], existing: [staleBlog, docs])
    try expect(merged.count == 2, "merge unions recoverable batches by destination")
    try expect(merged.first { $0.threadKey == "blog" }?.items.map(\.rowId) == [2], "the newest startedAt wins per destination")
    try expect(merged.contains { $0.threadKey == "docs" }, "an existing-only destination survives the merge")
    try expect(merged.last?.threadKey == "docs", "the merged list stays ordered oldest-to-newest")

    let many = (0..<9).map { makeBatch("t\($0)", startedAt: "2026-07-03T12:00:0\($0).000Z", rowId: Int64(10 + $0)) }
    let capped = mergeRecoverablePromptBatchesForTesting(incoming: Array(many.suffix(4)), existing: Array(many.prefix(5)))
    try expect(capped.count == 8, "merge caps the keyed list at \(maxRecoverablePromptBatchEntries)")
    try expect(!capped.contains { $0.threadKey == "t0" }, "the cap drops the oldest destination first")
}

func testInlineReplyRoutesToAnchoredThread() async throws {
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
        threadOriginatorGuid: "bridge-sent-1"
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
        state.thread(forKey: "blog")?.activeJob == nil && state.thread(forKey: "blog")?.codexThreadId == "sess-blog-2"
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 1, "anchored reply runs exactly one codex job")
    try expect(invocations.first?.sessionId == "sess-blog", "anchored batch resumes the blog thread's codex session")
    try expect(final.threads?.count == 1, "anchored reply reuses the blog thread instead of creating a new one")
    let blog = final.thread(forKey: "blog")
    try expect(blog?.threadStatus == .idle, "blog thread returns to idle after the job completes")
    try expect((blog?.lastActivityAt ?? "") > "2026-07-03T00:00:00.000Z", "blog thread activity is stamped by the job")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first?.contains("anchored reply done") == true, "anchored job replies with the codex response")
    try expect(replies.allSatisfy { !$0.contains("【") }, "single live thread replies stay untagged")
}

func testUnanchoredPromptSticksToLiveThread() async throws {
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
        state.thread(forKey: "blog")?.activeJob == nil
            && state.thread(forKey: "blog")?.codexThreadId == "sess-new"
    }
    try expect(final.threads?.count == 1, "sticky continuity keeps a single line of conversation instead of forking")
    try expect(final.thread(forKey: "fix-the-sticky-header") == nil, "no slug thread is created while a live thread exists")
    try expect(backend.invocationsSnapshot().first?.sessionId == "sess-blog", "the unanchored prompt resumes the live thread's codex session")
    let replies = try await waitForAggregatorReplies(sink, count: 1)
    try expect(replies.first == "header fixed", "the reply stays untagged while a single thread is live")
}

/// Sticky continuity never targets pinned automation threads: with only an
/// automation thread live, an unanchored message opens a fresh thread
/// instead of resuming the automation's own Codex session.
func testStickyContinuityExcludesPinnedAutomationThreads() async throws {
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
        state.thread(forKey: "fix-the-sticky-header") != nil
            && state.thread(forKey: "fix-the-sticky-header")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().first?.sessionId == nil, "the new thread never resumes the automation's heartbeat session")
    try expect(final.thread(forKey: "morning-digest")?.activeJob == nil, "the pinned automation thread never receives the batch")
    try expect(final.threads?.count == 2, "an unanchored message beside only a pinned thread opens a fresh thread")
}

/// Sticky continuity routes an unanchored batch into a RUNNING thread: the
/// items land in that thread's keyed pending batch (no second concurrent
/// job), the sender gets exactly one queued ack, and the batch runs after
/// the job finishes.
func testStickyContinueAtRunningThreadQueuesAndAcksOnce() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var blog = BridgeThread.forTesting(key: "blog")
    blog.codexThreadId = "sess-blog"
    seeded.upsertThread(blog)
    // A second live thread so taggedText actually prefixes 【blog】.
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "blog-guid", threadKey: "blog", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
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
    let queued = try await waitForAggregatorState(stores) { state in
        state.pendingBatches?.contains { batch in
            batch.threadKey == "blog" && batch.items.contains { $0.text == "also update the header" }
        } == true
    }
    try expect(queued.thread(forKey: "blog")?.activeJob != nil, "the running job is untouched by the re-queued batch")
    let acks = sink.repliesSnapshot().filter { $0.contains(steeringQueuedAckText) }
    try expect(acks.count == 1, "the re-queued batch acks exactly once, got \(acks.count)")
    try expect(acks.first == "【blog】 \(steeringQueuedAckText)", "the ack is tagged with the running thread's name")

    // Another tick before release: the finalized batch stays gated behind
    // the running job — no second invocation yet.
    _ = try await service.tick()
    try expect(backend.invocationsSnapshot().count == 1, "no second concurrent job starts while blog is running")

    backend.release()
    _ = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "blog")?.activeJob == nil
    }
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.thread(forKey: "blog")?.activeJob == nil
    }
    let queuedJob = backend.invocationsSnapshot().last
    try expect(queuedJob?.promptText.contains("also update the header") == true, "the queued batch runs after the job finishes and carries the routed text")
    try expect(queuedJob?.sessionId == "sess-blog-2", "the queued batch resumes blog's updated Codex session")
    try expect(final.threads?.count == 2, "no new thread is created by continue-at-running routing")
    try expect(sink.repliesSnapshot().filter { $0.contains(steeringQueuedAckText) }.count == 1, "running the queued batch never re-acks")
    try expect(final.thread(forKey: "blog")?.summary == "also update the header", "completion of the queued batch refreshes the summary")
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

func testConcurrentThreadsRespectCap() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.codex.maxConcurrentThreads = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    for key in ["alpha", "beta"] {
        seeded.threads = (seeded.threads ?? []) + [BridgeThread(
            key: key,
            displayName: key,
            recipient: "+15206099095",
            service: "iMessage",
            codexThreadId: "sess-\(key)",
            createdAt: "2026-07-03T00:00:00.000Z",
            lastActivityAt: "2026-07-03T00:00:00.000Z"
        )]
        seeded.appendSentMessageRef(SentMessageRef(guid: "sent-\(key)", threadKey: key, sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    }
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "m-alpha", text: "work on alpha", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [], threadOriginatorGuid: "sent-alpha"),
        MessageItem(rowId: 2, guid: "m-beta", text: "work on beta", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [], threadOriginatorGuid: "sent-beta")
    ])
    let sink = AggregatorCapturingReplySink()
    let backend = AggregatorRecordingCodexBackend(response: "done", sessionIdToReturn: "sess-updated", gated: true)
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

    let midway = try stores.state.load()
    try expect(midway.thread(forKey: "alpha")?.activeJob != nil, "first queued batch starts its thread's job")
    try expect(midway.thread(forKey: "beta")?.activeJob == nil, "second batch stays queued while the cap is reached")
    // The first job runs on a detached task; wait for its backend call to land
    // before asserting the exact count (which can only be gated to 1).
    try await waitForAggregatorInvocations(backend, count: 1)
    try expect(backend.invocationsSnapshot().count == 1, "only one codex invocation while maxConcurrentThreads is 1")

    backend.release()
    _ = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "alpha")?.activeJob == nil
    }
    _ = try await service.tick()
    let final = try await waitForAggregatorState(stores) { state in
        state.thread(forKey: "beta")?.activeJob == nil && state.thread(forKey: "beta")?.codexThreadId == "sess-updated"
    }
    let invocations = backend.invocationsSnapshot()
    try expect(invocations.count == 2, "the queued batch starts after the first job frees the cap")
    try expect(invocations.last?.sessionId == "sess-beta", "the second job resumes its own thread's codex session")
    try expect(final.thread(forKey: "alpha")?.codexThreadId == "sess-updated", "first thread's codex session is updated after its job")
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

func testThreadsCommandListsRegistry() async throws {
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
    blog.summary = "Writing the launch post"
    blog.lastActivityAt = "2026-07-03T11:00:00.000Z"
    seeded.upsertThread(blog)
    var desktop = BridgeThread.forTesting(key: "desktop")
    desktop.pinned = true
    desktop.cwd = "/Users/moss/Developer/Codex Misc"
    desktop.lastActivityAt = "2026-07-03T10:00:00.000Z"
    seeded.upsertThread(desktop)
    try stores.state.save(seeded)
    let source = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "threads-1", text: "/threads", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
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
    try expect(text.contains("Threads (2):"), "the threads reply headers with the live thread count")
    try expect(text.contains("【blog】"), "the threads reply lists the running thread's display name")
    try expect(text.contains("【desktop】"), "the threads reply lists the idle thread's display name")
    try expect(text.contains(ThreadStatus.running.rawValue), "the threads reply shows the running thread's status word")
    try expect(text.contains(ThreadStatus.idle.rawValue), "the threads reply shows the idle thread's status word")
    try expect(text.contains("Writing the launch post"), "the threads reply includes the running thread's summary")
    try expect(text.contains("(Codex Misc)"), "the threads reply includes the idle thread's cwd basename")
    try expect(text.contains("[pinned]"), "the threads reply flags the pinned thread")

    // Empty registry: the sentinel line, not an empty list.
    let emptyPaths = testPaths()
    try ensureRuntimeDirectories(emptyPaths)
    let emptyStores = RuntimeStores(paths: emptyPaths)
    var emptyConfig = defaultBridgeConfig(paths: emptyPaths)
    emptyConfig.allowedSender = "+15206099095"
    try emptyStores.config.save(emptyConfig)
    let emptySource = AggregatorQueueMessageSource(messages: [
        MessageItem(rowId: 1, guid: "threads-empty", text: "/threads", handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T11:59:00.000Z", attachments: [])
    ])
    let emptySink = AggregatorCapturingReplySink()
    let emptyService = BridgeService(
        paths: emptyPaths,
        stores: emptyStores,
        makeSource: { _ in emptySource },
        makeReplySink: { _ in emptySink },
        makeCodex: { _ in AggregatorUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await emptyService.initialize()
    _ = try await emptyService.tick()
    let emptyReplies = try await waitForAggregatorReplies(emptySink, count: 1)
    try expect(emptyReplies.first == "No threads. Send any prompt to start one.", "an empty registry returns the no-threads sentence verbatim")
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

private func waitForAggregatorState(_ stores: RuntimeStores, timeout: TimeInterval = 10, condition: (BridgeState) -> Bool) async throws -> BridgeState {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let state = try stores.state.load()
        if condition(state) { return state }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for bridge state condition")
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
    let m = MessageItem.forTesting(rowId: 6, guid: "g6", text: "new message")
    _ = state.appendPendingBatchMessage(m, threadKey: nil, batchWindowMs: 11_000, messageDate: base)
    try expect(state.pendingBatch == nil, "legacy singular batch is folded on first touch")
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
    INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_guid, associated_message_type)
    VALUES (12, 'guid-12', '', 0, 1000000011, 'iMessage', 1, 'p:0/bridge-sent-1', 2001);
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
    try expect(tapback?.associatedMessageType == 2001, "tapback type is read")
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
        record(Invocation(sessionId: sessionId, promptText: request.promptText))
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
