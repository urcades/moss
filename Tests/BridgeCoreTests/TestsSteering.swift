@testable import BridgeCore
import Foundation

func runSteeringTests() async throws {
    try await testInteractiveCallbackQuestionIsTaggedIndexedAndTracksThreadStatus()
    try await testExpiredCallbackTimeoutTextIsTaggedAndIndexed()
    try await testDetachedJobRecoveryTextIsTaggedAndIndexed()
    try await testTapbackLikeAnswersPendingQuestionYes()
    try await testTapbackDislikeAnswersPendingQuestionNo()
    try await testTapbackAnswerOnStaleQuestionMessageIsNoOp()
    try await testTapbackDislikeCancelsRunningThread()
    try await testTapbackDislikeQueuesRethinkOnIdleThread()
    try await testTapbackDislikeRethinkDedupsWhileQueued()
    try await testTapbackQuestionRepliesWithThreadStatus()
    try await testCustomEmojiTapbackQueuesConversationalTurn()
    try await testTapbackRemovalQueuesConversationalTurn()
    try await testTapbackUnresolvableTargetIsNoOp()
    try await testSteeringAckOncePerBatchAtRunningThreadAndBatchRunsAfterCompletion()
    try await testSteeringAckAbsentForAnchoredTextAtIdleThread()
}

/// Task 1 callback flow: the "Codex needs your input…" send is tagged with
/// the owning thread's name, indexed in sentMessageIndex with kind question,
/// and the thread transitions running → waitingForUser → running as the
/// callback is claimed and then answered.
func testInteractiveCallbackQuestionIsTaggedIndexedAndTracksThreadStatus() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    config.timeoutMs = 10_000
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "probe"))
    // A second live thread so taggedText actually prefixes 【probe】.
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "sent-probe", threadKey: "probe", sentAt: "2026-07-03T00:00:01.000Z", kind: .reply))
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "steer-trigger", text: "Trigger the callback probe.",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: [],
            threadOriginatorGuid: "sent-probe"
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = SteeringGatedResponderBackend()
    let sliceKey = "slice-2025-12-31-night"
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        makeDefaultCodex: { _, responder in
            backend.responder = responder
            return backend
        },
        useDefaultCodexBackend: true,
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let waiting = try await waitForSteeringState(stores) { state in
        state.pendingInteractiveCallback?.status == "pending"
            && state.thread(forKey: sliceKey)?.threadStatus == .waitingForUser
    }
    try expect(waiting.thread(forKey: sliceKey)?.activeJob != nil, "the waiting slice still holds its active job")
    let questionSends = try await waitForSteeringReplies(sink, count: 1)
        .filter { $0.text.contains("Codex needs your input to continue:") }
    try expect(questionSends.count == 1, "exactly one callback question is texted")
    try expect(questionSends.first?.text.hasPrefix("【December 31 (Night)】 ") == true, "the callback question is tagged with the owning slice title")
    let questionIndexed = try await waitForSteeringState(stores) { state in
        state.sentMessageIndex?.contains { $0.guid == questionSends.first?.dbGuid } == true
    }
    let questionRef = questionIndexed.sentMessageIndex?.last { $0.guid == questionSends.first?.dbGuid }
    try expect(questionRef?.messageKind == .question, "the callback question send is indexed with kind question")
    try expect(questionRef?.threadKey == sliceKey, "the callback question send is indexed under the owning slice")

    source.append(MessageItem(
        rowId: 2, guid: "steer-answer", text: "blue",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-01-01T00:00:01.000Z", attachments: []
    ))
    _ = try await service.tick()
    let answered = try await waitForSteeringState(stores) { state in
        state.pendingInteractiveCallback == nil
            && state.thread(forKey: sliceKey)?.threadStatus == .running
    }
    try expect(answered.thread(forKey: sliceKey)?.activeJob != nil, "the answered slice resumes running while the turn finishes")
    let confirmations = try await waitForSteeringReplies(sink, count: 2)
        .filter { $0.text.contains("Got it. I captured that reply for the pending Codex prompt.") }
    try expect(confirmations.count == 1, "exactly one confirmation is texted")
    try expect(confirmations.first?.text.hasPrefix("【December 31 (Night)】 ") == true, "the confirmation is tagged with the owning slice title")
    let confirmationIndexed = try await waitForSteeringState(stores) { state in
        state.sentMessageIndex?.contains { $0.guid == confirmations.first?.dbGuid } == true
    }
    let confirmationRef = confirmationIndexed.sentMessageIndex?.last { $0.guid == confirmations.first?.dbGuid }
    try expect(confirmationRef?.messageKind == .reply, "the confirmation send is indexed with kind reply")
    try expect(confirmationRef?.threadKey == sliceKey, "the confirmation send is indexed under the owning slice")

    backend.release()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: sliceKey)?.activeJob == nil
    }
    try expect(final.thread(forKey: sliceKey)?.threadStatus == .idle, "the finished turn returns the slice to idle")
    try expect(final.thread(forKey: sliceKey)?.closedAt != nil, "the historical slice recloses after its callback turn")
    try expect(sink.repliesSnapshot().contains { $0.text.contains("Callback completed with blue.") }, "the resumed turn sends its final answer")
}

/// Task 1 tick-side expiry: the timeout text for a pending callback is
/// tagged with the owning thread's name and indexed with kind progress —
/// never question — so a tapback on the notice can never bind an answer.
func testExpiredCallbackTimeoutTextIsTaggedAndIndexed() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var busy = BridgeThread.forTesting(key: "busy")
    busy.activeJob = ActiveJob.forTesting(jobId: "job-busy", threadKey: "busy")
    busy.status = ThreadStatus.waitingForUser.rawValue
    seeded.upsertThread(busy)
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.pendingInteractiveCallback = PendingInteractiveCallback(
        callbackId: "cb-expired",
        jobId: "job-busy",
        method: "item/tool/requestUserInput",
        recipient: "+15206099095",
        service: "iMessage",
        prompt: "Pick one.",
        createdAt: "2026-07-03T11:50:00.000Z",
        expiresAt: "2026-07-03T11:59:00.000Z",
        status: "pending"
    )
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()

    let timeoutSends = sink.repliesSnapshot().filter { $0.text.contains("The pending Codex prompt timed out waiting for your reply.") }
    try expect(timeoutSends.count == 1, "the expired callback texts exactly one timeout notice")
    try expect(timeoutSends.first?.text.hasPrefix("【busy】 ") == true, "the timeout notice is tagged with the owning thread's name")
    let final = try stores.state.load()
    let timeoutRef = final.sentMessageIndex?.last { $0.guid == timeoutSends.first?.dbGuid }
    try expect(timeoutRef?.messageKind == .progress, "the timeout notice is indexed with kind progress so it can never bind a tapback answer")
    try expect(timeoutRef?.threadKey == "busy", "the timeout notice is indexed under the owning thread")
    try expect(final.pendingInteractiveCallback == nil, "the expired callback is cleared")

    // A 👍 anchored to the timeout NOTICE is a no-op — progress messages
    // have no like action, so the notice can never answer anything.
    await service.handleTapback(makeTapback(rowId: 20, guid: "tap-timeout-notice", type: 2001, targetGuid: timeoutSends.first!.dbGuid))

    try expect(sink.repliesSnapshot().count == 1, "a like on the timeout notice never immediately texts a reply")
    let afterTapback = try stores.state.load()
    try expect(afterTapback.pendingInteractiveCallback == nil, "a like on the timeout notice never resurrects a callback")
}

/// Task 1 detached-job recovery: the "job stopped" text is tagged with the
/// recovered thread's name and indexed with kind progress.
func testDetachedJobRecoveryTextIsTaggedAndIndexed() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var detached = BridgeThread.forTesting(key: "detached")
    var job = ActiveJob.forTesting(jobId: "job-detached", threadKey: "detached")
    // A pid beyond macOS's pid range so the process is never running, and a
    // last event >30s before the fixed clock so recovery fires immediately.
    job.codexPid = 999_999
    job.lastEventAt = "2026-07-03T00:00:00.000Z"
    detached.activeJob = job
    detached.status = ThreadStatus.running.rawValue
    seeded.upsertThread(detached)
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    _ = try await service.tick()

    let recoverySends = sink.repliesSnapshot().filter { $0.text.contains("That active job stopped before it could finish, so I cleared it.") }
    try expect(recoverySends.count == 1, "the detached job texts exactly one recovery notice")
    try expect(recoverySends.first?.text.hasPrefix("【detached】 ") == true, "the recovery notice is tagged with the recovered thread's name")
    let final = try stores.state.load()
    let recoveryRef = final.sentMessageIndex?.last { $0.guid == recoverySends.first?.dbGuid }
    try expect(recoveryRef?.messageKind == .progress, "the recovery notice is indexed with kind progress")
    try expect(recoveryRef?.threadKey == "detached", "the recovery notice is indexed under the recovered thread")
    try expect(final.thread(forKey: "detached")?.activeJob == nil, "the detached job is cleared")
    try expect(final.thread(forKey: "detached")?.threadStatus == .failed, "the recovered thread is marked failed")
}

// MARK: - Task 2: tapback vocabulary v1

/// Shared seed for the tapback answer tests: a waiting thread whose job owns
/// the pending callback (bound to its question message via questionGuid), a
/// second live thread so tags apply, and two indexed question sends — the
/// stale one from an earlier callback and the current one the tapback must
/// anchor to.
private func makeTapbackAnswerFixture() throws -> (stores: RuntimeStores, service: BridgeService, sink: SteeringCapturingReplySink) {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var probe = BridgeThread.forTesting(key: "probe")
    probe.activeJob = ActiveJob.forTesting(jobId: "job-probe", threadKey: "probe")
    probe.status = ThreadStatus.waitingForUser.rawValue
    seeded.upsertThread(probe)
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.pendingInteractiveCallback = PendingInteractiveCallback(
        callbackId: "cb-tapback",
        jobId: "job-probe",
        method: "item/tool/requestUserInput",
        recipient: "+15206099095",
        service: "iMessage",
        prompt: "Ship it?",
        createdAt: "2026-07-03T11:55:00.000Z",
        expiresAt: "2026-07-03T13:00:00.000Z",
        status: "pending",
        questionGuid: "question-guid"
    )
    seeded.appendSentMessageRef(SentMessageRef(guid: "stale-question-guid", threadKey: "probe", sentAt: "2026-07-03T11:40:00.000Z", kind: .question))
    seeded.appendSentMessageRef(SentMessageRef(guid: "question-guid", threadKey: "probe", sentAt: "2026-07-03T11:55:00.000Z", kind: .question))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    return (stores, service, sink)
}

private func makeTapback(rowId: Int64, guid: String, type: Int, targetGuid: String, emoji: String? = nil) -> MessageItem {
    MessageItem(
        rowId: rowId, guid: guid, text: "",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-07-03T11:59:00.000Z", attachments: [],
        associatedMessageGuid: "p:0/\(targetGuid)",
        associatedMessageType: type,
        associatedMessageEmoji: emoji
    )
}

private func makeConversationalTapbackFixture() throws -> (stores: RuntimeStores, service: BridgeService, backend: SteeringRecordingCodexBackend) {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "quiet"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "reply-guid", threadKey: "quiet", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let backend = SteeringRecordingCodexBackend(response: "reaction noted", sessionIdToReturn: "sess-reaction")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in SteeringCapturingReplySink() },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    return (stores, service, backend)
}

func testCustomEmojiTapbackQueuesConversationalTurn() async throws {
    let (stores, service, backend) = try makeConversationalTapbackFixture()
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 20, guid: "tap-dove", type: 2006, targetGuid: "reply-guid", emoji: "🕊️"))
    _ = try await service.tick()

    _ = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: "quiet")?.activeJob == nil
    }
    let prompt = backend.invocationsSnapshot().first?.promptText ?? ""
    try expect(prompt.contains("added the 🕊️ reaction"), "a custom emoji tapback becomes conversational prompt input")
    try expect(prompt.contains("reply-guid"), "the conversational tapback prompt preserves its target guid")
}

func testTapbackRemovalQueuesConversationalTurn() async throws {
    let (stores, service, backend) = try makeConversationalTapbackFixture()
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 21, guid: "tap-like-removed", type: 3001, targetGuid: "reply-guid"))
    _ = try await service.tick()

    _ = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: "quiet")?.activeJob == nil
    }
    let prompt = backend.invocationsSnapshot().first?.promptText ?? ""
    try expect(prompt.contains("removed the 👍 reaction"), "removing a tapback becomes conversational prompt input")
}

/// 👍 on a pending question answers the callback "yes" and confirms like a
/// texted reply would; a second 👍 after the callback is answered is a no-op.
func testTapbackLikeAnswersPendingQuestionYes() async throws {
    let (stores, service, sink) = try makeTapbackAnswerFixture()
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 5, guid: "tap-like", type: 2001, targetGuid: "question-guid"))

    let after = try stores.state.load()
    try expect(after.pendingInteractiveCallback?.status == "answered", "a like on the pending question answers the callback")
    try expect(after.pendingInteractiveCallback?.responseText == "yes", "the synthesized answer is \"yes\"")
    try expect(after.thread(forKey: "probe")?.threadStatus == .running, "the answered thread resumes running")
    let confirmations = sink.repliesSnapshot().filter { $0.text.contains("Got it. I captured that reply for the pending Codex prompt.") }
    try expect(confirmations.count == 1, "the tapback answer sends exactly one confirmation")
    try expect(confirmations.first?.text.hasPrefix("【probe】 ") == true, "the confirmation is tagged with the owning thread's name")

    await service.handleTapback(makeTapback(rowId: 6, guid: "tap-like-again", type: 2001, targetGuid: "question-guid"))

    let final = try stores.state.load()
    try expect(final.pendingInteractiveCallback?.responseText == "yes", "a second like after the answer changes nothing")
    try expect(sink.repliesSnapshot().count == 1, "a like without a pending callback is an info-logged no-op")
}

/// 👎 on a pending question answers the callback "no".
func testTapbackDislikeAnswersPendingQuestionNo() async throws {
    let (stores, service, sink) = try makeTapbackAnswerFixture()
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 5, guid: "tap-dislike", type: 2002, targetGuid: "question-guid"))

    let after = try stores.state.load()
    try expect(after.pendingInteractiveCallback?.status == "answered", "a dislike on the pending question answers the callback")
    try expect(after.pendingInteractiveCallback?.responseText == "no", "the synthesized answer is \"no\"")
    try expect(after.thread(forKey: "probe")?.threadStatus == .running, "the answered thread resumes running")
    try expect(sink.repliesSnapshot().contains { $0.text.hasPrefix("【probe】 Got it.") }, "the tapback answer is confirmed like a texted reply")
}

/// Message-level binding: a 👍 anchored to an OLD question message while a
/// NEWER callback pends is an info-logged no-op — only a tapback anchored to
/// the pending callback's own question message answers it.
func testTapbackAnswerOnStaleQuestionMessageIsNoOp() async throws {
    let (stores, service, sink) = try makeTapbackAnswerFixture()
    let paths = stores.paths
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 5, guid: "tap-stale", type: 2001, targetGuid: "stale-question-guid"))

    let after = try stores.state.load()
    try expect(after.pendingInteractiveCallback?.status == "pending", "a like anchored to a stale question leaves the newer callback pending")
    try expect(after.thread(forKey: "probe")?.threadStatus == .waitingForUser, "the waiting thread is untouched")
    try expect(sink.repliesSnapshot().isEmpty, "a stale-question like never texts a reply")
    let log = (try? String(contentsOf: paths.logsDir.appendingPathComponent("swift-helper.log"), encoding: .utf8)) ?? ""
    try expect(log.contains("INFO Ignoring tapback answer \"yes\" for thread probe: the tapback anchors to stale-question-guid, not the pending callback's question question-guid."), "the stale anchor is info-logged")

    // The same callback still answers when the tapback anchors to ITS question.
    await service.handleTapback(makeTapback(rowId: 6, guid: "tap-current", type: 2001, targetGuid: "question-guid"))

    let final = try stores.state.load()
    try expect(final.pendingInteractiveCallback?.status == "answered", "a like anchored to the current question still answers the callback")
    try expect(final.pendingInteractiveCallback?.responseText == "yes", "the synthesized answer is \"yes\"")
}

/// 👎 on a running thread's reply/progress message cancels that thread's job.
func testTapbackDislikeCancelsRunningThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var busy = BridgeThread.forTesting(key: "busy")
    busy.activeJob = ActiveJob.forTesting(jobId: "job-busy", threadKey: "busy")
    busy.status = ThreadStatus.running.rawValue
    seeded.upsertThread(busy)
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "progress-guid", threadKey: "busy", sentAt: "2026-07-03T11:58:00.000Z", kind: .progress))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 7, guid: "tap-cancel", type: 2002, targetGuid: "progress-guid"))

    let after = try stores.state.load()
    try expect(after.thread(forKey: "busy")?.activeJob == nil, "a dislike on a running thread's message cancels its job")
    try expect(after.thread(forKey: "busy")?.threadStatus == .idle, "the canceled thread returns to idle")
    let replies = sink.repliesSnapshot()
    try expect(replies.count == 1, "the cancel sends exactly one reply")
    try expect(replies.first?.text == "Canceled the active Codex job in 【busy】.", "the cancel reply keeps /cancel's exact voice as-is")
    let cancelRef = after.sentMessageIndex?.last { $0.guid == replies.first?.dbGuid }
    try expect(cancelRef?.threadKey == "busy", "the cancel reply is indexed under the canceled thread")
    try expect(cancelRef?.messageKind == .reply, "the cancel reply is indexed with kind reply")
}

/// 👎 on an idle live thread's reply queues a rethink follow-up turn through
/// the normal per-destination batch → job pipeline, and the revision arrives
/// tagged.
func testTapbackDislikeQueuesRethinkOnIdleThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "quiet"))
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "reply-guid", threadKey: "quiet", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let backend = SteeringRecordingCodexBackend(response: "revised answer", sessionIdToReturn: "sess-rethink")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 8, guid: "tap-rethink", type: 2002, targetGuid: "reply-guid"))
    _ = try await service.tick()

    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: "quiet")?.activeJob == nil
    }
    try expect(backend.invocationsSnapshot().first?.promptText.contains(tapbackRethinkPromptText) == true, "the rethink prompt runs through the normal batch pipeline")
    try expect(final.thread(forKey: "quiet")?.threadStatus == .idle, "the rethink turn finishes back at idle")
    let replies = try await waitForSteeringReplies(sink, count: 1)
    try expect(replies.first?.text == "【quiet】 revised answer", "the revision arrives tagged with the thread's name")
}

/// A second 👎 while the first rethink is still queued is an info-logged
/// skip: the next turn carries the rethink prompt exactly once.
func testTapbackDislikeRethinkDedupsWhileQueued() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "quiet"))
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "reply-guid", threadKey: "quiet", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let backend = SteeringRecordingCodexBackend(response: "revised once", sessionIdToReturn: "sess-rethink-dedup")
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: { fixedNow }
    )
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 8, guid: "tap-rethink-one", type: 2002, targetGuid: "reply-guid"))
    await service.handleTapback(makeTapback(rowId: 9, guid: "tap-rethink-two", type: 2002, targetGuid: "reply-guid"))
    _ = try await service.tick()

    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: "quiet")?.activeJob == nil
    }
    let prompt = backend.invocationsSnapshot().first?.promptText ?? ""
    try expect(prompt.components(separatedBy: tapbackRethinkPromptText).count == 2, "the deduped turn carries the rethink prompt exactly once")
    try expect(final.thread(forKey: "quiet")?.threadStatus == .idle, "the deduped rethink turn finishes back at idle")
    let log = (try? String(contentsOf: paths.logsDir.appendingPathComponent("swift-helper.log"), encoding: .utf8)) ?? ""
    try expect(log.contains("INFO Skipping rethink for thread quiet: a pending batch already carries the rethink prompt."), "the duplicate dislike is info-logged as a skip")
}

/// ❓ on any bridge message replies immediately with a plain-words status of
/// that thread — no Codex call.
func testTapbackQuestionRepliesWithThreadStatus() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var busy = BridgeThread.forTesting(key: "busy")
    var job = ActiveJob.forTesting(jobId: "job-busy", threadKey: "busy")
    job.lastObservedSummary = "Compiling the header."
    // The test runner's own pid, so startup recovery sees a running process
    // and preserves the seeded job summary instead of repainting it.
    job.codexPid = ProcessInfo.processInfo.processIdentifier
    busy.activeJob = job
    busy.status = ThreadStatus.running.rawValue
    seeded.upsertThread(busy)
    var quiet = BridgeThread.forTesting(key: "quiet")
    quiet.summary = "Built the sticky header."
    seeded.upsertThread(quiet)
    seeded.appendSentMessageRef(SentMessageRef(guid: "busy-guid", threadKey: "busy", sentAt: "2026-07-03T11:58:00.000Z", kind: .progress))
    seeded.appendSentMessageRef(SentMessageRef(guid: "quiet-guid", threadKey: "quiet", sentAt: "2026-07-03T11:58:30.000Z", kind: .reply))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    await service.handleTapback(makeTapback(rowId: 9, guid: "tap-status-busy", type: 2005, targetGuid: "busy-guid"))
    await service.handleTapback(makeTapback(rowId: 10, guid: "tap-status-quiet", type: 2005, targetGuid: "quiet-guid"))

    let replies = sink.repliesSnapshot()
    try expect(replies.count == 2, "each question tapback sends exactly one status reply")
    let busyStatus = replies[0].text
    try expect(busyStatus.hasPrefix("【busy】 is running."), "the running thread's status names the thread and its state")
    try expect(busyStatus.contains("Working on: test"), "the running thread's status includes the job preview")
    try expect(busyStatus.contains("Latest: Compiling the header."), "the running thread's status includes the latest observed summary")
    let quietStatus = replies[1].text
    try expect(quietStatus.hasPrefix("【quiet】 is idle."), "the idle thread's status names the thread and its state")
    try expect(quietStatus.contains("Summary: Built the sticky header."), "the idle thread's status includes the thread summary")
    // forTesting's lastActivityAt is 2026-07-03T00:00:00Z; the fixed clock is
    // 12:00Z, so the plain-words phrase is deterministic.
    try expect(quietStatus.contains("Last activity: 12h ago"), "the idle thread's status renders last activity as a plain-words relative phrase")
    let after = try stores.state.load()
    let statusRef = after.sentMessageIndex?.last { $0.guid == replies[0].dbGuid }
    try expect(statusRef?.threadKey == "busy", "the status reply is indexed under its thread")
    try expect(statusRef?.messageKind == .progress, "the status reply is indexed with kind progress")
}

/// Unresolvable targets and closed threads remain safe no-ops, while a
/// formerly unlisted reaction on a live indexed message becomes input.
func testTapbackUnresolvableTargetIsNoOp() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    var gone = BridgeThread.forTesting(key: "gone")
    gone.closedAt = "2026-07-03T11:00:00.000Z"
    seeded.upsertThread(gone)
    seeded.upsertThread(BridgeThread.forTesting(key: "alive"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "gone-guid", threadKey: "gone", sentAt: "2026-07-03T10:59:00.000Z", kind: .reply))
    seeded.appendSentMessageRef(SentMessageRef(guid: "alive-guid", threadKey: "alive", sentAt: "2026-07-03T11:30:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let sink = SteeringCapturingReplySink()
    let fixedNow = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in SteeringQueueMessageSource(messages: []) },
        makeReplySink: { _ in sink },
        makeCodex: { _ in SteeringUnusedCodexBackend() },
        now: { fixedNow }
    )
    try await service.initialize()

    // Not bridge-sent (or aged out of the index).
    await service.handleTapback(makeTapback(rowId: 11, guid: "tap-mystery", type: 2005, targetGuid: "mystery-guid"))
    // Indexed, but the thread is closed.
    await service.handleTapback(makeTapback(rowId: 12, guid: "tap-gone", type: 2002, targetGuid: "gone-guid"))
    // Resolvable ordinary reaction becomes conversational input.
    await service.handleTapback(makeTapback(rowId: 13, guid: "tap-loved", type: 2000, targetGuid: "alive-guid"))

    try expect(sink.repliesSnapshot().isEmpty, "unresolvable and unlisted tapbacks never text a reply")
    let after = try stores.state.load()
    try expect(after.thread(forKey: "alive")?.closedAt == nil, "the live thread is untouched")
    let log = (try? String(contentsOf: paths.logsDir.appendingPathComponent("swift-helper.log"), encoding: .utf8)) ?? ""
    try expect(log.contains("INFO Ignoring ❓ tapback tap-mystery"), "the unresolvable target is info-logged")
    try expect(log.contains("INFO Ignoring 👎 tapback tap-gone: thread gone is closed."), "the closed thread is info-logged")
}

// MARK: - Task 3: steering ack for texts queued at running threads

/// Anchored texts arriving while their thread is RUNNING get exactly one
/// immediate ack per batch open — not one per message — and the queued batch
/// still runs through the normal pipeline once the current job finishes.
func testSteeringAckOncePerBatchAtRunningThreadAndBatchRunsAfterCompletion() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "busy"))
    // A second live thread so taggedText actually prefixes 【busy】.
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "busy-guid", threadKey: "busy", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    func anchored(rowId: Int64, guid: String, text: String, receivedAt: String) -> MessageItem {
        MessageItem(
            rowId: rowId, guid: guid, text: text,
            handleId: "+15206099095", service: "iMessage",
            receivedAt: receivedAt, attachments: [],
            threadOriginatorGuid: "busy-guid"
        )
    }
    let source = SteeringQueueMessageSource(messages: [
        anchored(rowId: 1, guid: "steer-start", text: "begin the refactor", receivedAt: "2026-01-01T00:00:00.000Z")
    ])
    let sink = SteeringCapturingReplySink()
    let backend = SteeringGatedFirstInvocationBackend(firstResponse: "first answer", laterResponse: "revised per steering")
    let sliceKey = "slice-2025-12-31-night"
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    _ = try await waitForSteeringState(stores) { state in
        state.thread(forKey: sliceKey)?.activeJob != nil
    }
    try expect(sink.repliesSnapshot().isEmpty, "the job-starting text arrived at an idle thread, so no ack is sent")

    // Two anchored messages with the same receivedAt land in one batch: the
    // first opens it (ack), the second only extends it (no second ack).
    source.append(anchored(rowId: 2, guid: "steer-two", text: "steer part one", receivedAt: "2026-01-01T00:00:01.000Z"))
    source.append(anchored(rowId: 3, guid: "steer-three", text: "steer part two", receivedAt: "2026-01-01T00:00:01.000Z"))
    _ = try await service.tick()

    let acks = sink.repliesSnapshot().filter { $0.text.contains(steeringQueuedAckText) }
    try expect(acks.count == 1, "a multi-message batch queued at a running thread acks exactly once, got \(acks.count)")
    try expect(acks.first?.text == "【December 31 (Night)】 \(steeringQueuedAckText)", "the ack is tagged with the running slice title")
    let afterAck = try stores.state.load()
    let ackRef = afterAck.sentMessageIndex?.last { $0.guid == acks.first?.dbGuid }
    try expect(ackRef?.messageKind == .progress, "the ack is indexed with kind progress")
    try expect(ackRef?.threadKey == sliceKey, "the ack is indexed under the running slice")
    try expect(afterAck.thread(forKey: sliceKey)?.activeJob != nil, "the running job is untouched by the queued steering batch")

    backend.release()
    _ = try await waitForSteeringState(stores) { state in
        state.thread(forKey: sliceKey)?.activeJob == nil
    }
    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 2 && state.thread(forKey: sliceKey)?.activeJob == nil
    }
    let steeringPrompt = backend.invocationsSnapshot().last?.promptText ?? ""
    try expect(steeringPrompt.contains("steer part one"), "the queued batch runs after job completion and carries the first steering text")
    try expect(steeringPrompt.contains("steer part two"), "the queued batch carries the second steering text in the same turn")
    try expect(final.thread(forKey: sliceKey)?.threadStatus == .idle, "the steering turn finishes back at idle")
    try expect(sink.repliesSnapshot().filter { $0.text.contains(steeringQueuedAckText) }.count == 1, "running the queued batch never re-acks")
    let steeringReplies = try await waitForSteeringReplies(sink, count: 3)
    try expect(steeringReplies.contains { $0.text == "【December 31 (Night)】 revised per steering" }, "the steering turn's reply arrives tagged")
}

/// Anchored texts at an idle thread route exactly as before: no ack, the
/// batch just starts the thread's next turn.
func testSteeringAckAbsentForAnchoredTextAtIdleThread() async throws {
    let paths = testPaths()
    try ensureRuntimeDirectories(paths)
    let stores = RuntimeStores(paths: paths)
    var config = defaultBridgeConfig(paths: paths)
    config.allowedSender = "+15206099095"
    config.batchWindowMs = 1
    try stores.config.save(config)
    var seeded = defaultBridgeState()
    seeded.upsertThread(BridgeThread.forTesting(key: "quiet"))
    seeded.upsertThread(BridgeThread.forTesting(key: "other"))
    seeded.appendSentMessageRef(SentMessageRef(guid: "quiet-guid", threadKey: "quiet", sentAt: "2026-07-03T11:58:00.000Z", kind: .reply))
    try stores.state.save(seeded)
    let source = SteeringQueueMessageSource(messages: [
        MessageItem(
            rowId: 1, guid: "idle-anchored", text: "tweak the footer",
            handleId: "+15206099095", service: "iMessage",
            receivedAt: "2026-01-01T00:00:00.000Z", attachments: [],
            threadOriginatorGuid: "quiet-guid"
        )
    ])
    let sink = SteeringCapturingReplySink()
    let backend = SteeringRecordingCodexBackend(response: "footer tweaked", sessionIdToReturn: "sess-idle-ack")
    let sliceKey = "slice-2025-12-31-night"
    let service = BridgeService(
        paths: paths,
        stores: stores,
        makeSource: { _ in source },
        makeReplySink: { _ in sink },
        makeCodex: { _ in backend },
        now: Date.init
    )
    try await service.initialize()

    _ = try await service.tick()
    let final = try await waitForSteeringState(stores) { state in
        backend.invocationsSnapshot().count == 1 && state.thread(forKey: sliceKey)?.activeJob == nil
    }
    try expect(final.thread(forKey: sliceKey)?.threadStatus == .idle, "the receipt-time slice finishes back at idle")
    let replies = try await waitForSteeringReplies(sink, count: 1)
    try expect(!replies.contains { $0.text.contains(steeringQueuedAckText) }, "an anchored text at an idle thread never acks")
    try expect(replies.first?.text == "【December 31 (Night)】 footer tweaked", "the slice turn's reply arrives tagged, with no ack before it")
}

// MARK: - Fixtures

final class SteeringQueueMessageSource: MessageSource, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [MessageItem]

    init(messages: [MessageItem]) {
        self.messages = messages
    }

    func append(_ message: MessageItem) {
        lock.lock()
        messages.append(message)
        lock.unlock()
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    private func takeMessages(afterRowId: Int64) -> [MessageItem] {
        lock.lock()
        defer { lock.unlock() }
        let result = messages.filter { $0.rowId > afterRowId }
        messages.removeAll()
        return result
    }

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        takeMessages(afterRowId: afterRowId)
    }
}

/// Captures every send and returns delivery evidence carrying a unique
/// dbGuid, so tests can assert exactly which sends were indexed by thread.
final class SteeringCapturingReplySink: ReplySink, @unchecked Sendable {
    struct Reply: Equatable {
        var recipient: String
        var service: String
        var text: String
        var dbGuid: String
    }

    private let lock = NSLock()
    private var replies: [Reply] = []

    func repliesSnapshot() -> [Reply] {
        lock.lock()
        defer { lock.unlock() }
        return replies
    }

    private func record(recipient: String, service: String, text: String) -> (guid: String, rowId: Int64) {
        lock.lock()
        defer { lock.unlock() }
        let guid = "steering-sent-\(replies.count + 1)"
        replies.append(Reply(recipient: recipient, service: service, text: text, dbGuid: guid))
        return (guid, Int64(replies.count))
    }

    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        let recorded = record(recipient: recipient, service: service, text: text)
        return OutboundDeliveryEvidence(transport: "test", dbRowId: recorded.rowId, detail: "captured text reply", dbGuid: recorded.guid)
    }

    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        let recorded = record(recipient: recipient, service: service, text: "attachment:\(filePath)")
        return OutboundDeliveryEvidence(transport: "test", dbRowId: recorded.rowId, detail: "captured attachment", dbGuid: recorded.guid)
    }
}

/// Default-backend stand-in that raises one requestUserInput callback via
/// the bridge responder, then holds the turn open until `release()` so tests
/// can observe the thread's post-answer running status deterministically.
final class SteeringGatedResponderBackend: CodexBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    var responder: CodexInteractiveCallbackResponder?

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

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        guard let responder else {
            throw TestFailure(description: "Expected interactive callback responder")
        }
        onEvent?(.sessionStarted("thread-steering"))
        onEvent?(.turnStarted("turn-steering"))
        let reply = try responder("item/tool/requestUserInput", 90, [
            "questions": [
                [
                    "id": "choice",
                    "header": "Steering",
                    "question": "Pick a steering answer"
                ]
            ]
        ])
        let result = reply["result"] as? [String: Any]
        let answers = result?["answers"] as? [String: Any]
        let choice = answers?["choice"] as? [String: Any]
        let values = choice?["answers"] as? [String]
        let answer = values?.first ?? ""
        while !isReleased() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return CodexResponse(text: "Callback completed with \(answer).", sessionId: "thread-steering", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

/// Records every invocation; the FIRST invocation holds its turn open until
/// `release()` (so a thread stays deterministically running while queued
/// steering texts arrive), and later invocations answer immediately.
final class SteeringGatedFirstInvocationBackend: CodexBackend, @unchecked Sendable {
    struct Invocation {
        var sessionId: String?
        var promptText: String
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []
    private var released = false
    private let firstResponse: String
    private let laterResponse: String

    init(firstResponse: String, laterResponse: String) {
        self.firstResponse = firstResponse
        self.laterResponse = laterResponse
    }

    func release() {
        lock.lock()
        released = true
        lock.unlock()
    }

    func invocationsSnapshot() -> [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    private func isReleased() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    /// Records the invocation and returns its 1-based ordinal.
    private func record(_ invocation: Invocation) -> Int {
        lock.lock()
        defer { lock.unlock() }
        invocations.append(invocation)
        return invocations.count
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        let ordinal = record(Invocation(sessionId: sessionId, promptText: request.promptText))
        onEvent?(.sessionStarted("thread-steering-gated"))
        onEvent?(.turnStarted("turn-steering-gated-\(ordinal)"))
        guard ordinal == 1 else {
            return CodexResponse(text: laterResponse, sessionId: "thread-steering-gated", stdout: "", stderr: "", args: [], outputPath: "")
        }
        while !isReleased() {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        return CodexResponse(text: firstResponse, sessionId: "thread-steering-gated", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

final class SteeringUnusedCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: "thread-steering-unused", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

/// Records every invocation (sessionId + prompt) and answers immediately.
final class SteeringRecordingCodexBackend: CodexBackend, @unchecked Sendable {
    struct Invocation {
        var sessionId: String?
        var promptText: String
    }

    private let lock = NSLock()
    private var invocations: [Invocation] = []
    private let response: String
    private let sessionIdToReturn: String

    init(response: String, sessionIdToReturn: String) {
        self.response = response
        self.sessionIdToReturn = sessionIdToReturn
    }

    func invocationsSnapshot() -> [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }

    private func record(_ invocation: Invocation) {
        lock.lock()
        invocations.append(invocation)
        lock.unlock()
    }

    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        record(Invocation(sessionId: sessionId, promptText: request.promptText))
        return CodexResponse(text: response, sessionId: sessionIdToReturn, stdout: "", stderr: "", args: [], outputPath: "")
    }
}

func waitForSteeringState(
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
    let threads = (latest.threads ?? []).map { "\($0.key){job=\($0.activeJob?.jobId ?? "nil"),slice=\($0.timeSliceId ?? "nil")}" }.joined(separator: ", ")
    throw TestFailure(description: "Timed out waiting for steering state condition at \(file):\(line); threads=[\(threads)]")
}

func waitForSteeringReplies(_ sink: SteeringCapturingReplySink, count: Int, timeout: TimeInterval = 10) async throws -> [SteeringCapturingReplySink.Reply] {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let replies = sink.repliesSnapshot()
        if replies.count >= count { return replies }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for \(count) steering replies; have \(sink.repliesSnapshot().map(\.text))")
}
