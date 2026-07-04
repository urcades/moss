import BridgeCore
import Foundation

func runSteeringTests() async throws {
    try await testInteractiveCallbackQuestionIsTaggedIndexedAndTracksThreadStatus()
    try await testExpiredCallbackTimeoutTextIsTaggedAndIndexed()
    try await testDetachedJobRecoveryTextIsTaggedAndIndexed()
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
            && state.thread(forKey: "probe")?.threadStatus == .waitingForUser
    }
    try expect(waiting.thread(forKey: "probe")?.activeJob != nil, "the waiting thread still holds its active job")
    let questionSends = sink.repliesSnapshot().filter { $0.text.contains("Codex needs your input to continue:") }
    try expect(questionSends.count == 1, "exactly one callback question is texted")
    try expect(questionSends.first?.text.hasPrefix("【probe】 ") == true, "the callback question is tagged with the owning thread's name")
    let questionRef = waiting.sentMessageIndex?.last { $0.guid == questionSends.first?.dbGuid }
    try expect(questionRef?.messageKind == .question, "the callback question send is indexed with kind question")
    try expect(questionRef?.threadKey == "probe", "the callback question send is indexed under the owning thread")

    source.append(MessageItem(
        rowId: 2, guid: "steer-answer", text: "blue",
        handleId: "+15206099095", service: "iMessage",
        receivedAt: "2026-01-01T00:00:01.000Z", attachments: []
    ))
    _ = try await service.tick()
    let answered = try await waitForSteeringState(stores) { state in
        state.pendingInteractiveCallback == nil
            && state.thread(forKey: "probe")?.threadStatus == .running
    }
    try expect(answered.thread(forKey: "probe")?.activeJob != nil, "the answered thread resumes running while the turn finishes")
    let confirmations = sink.repliesSnapshot().filter { $0.text.contains("Got it. I captured that reply for the pending Codex prompt.") }
    try expect(confirmations.count == 1, "exactly one confirmation is texted")
    try expect(confirmations.first?.text.hasPrefix("【probe】 ") == true, "the confirmation is tagged with the owning thread's name")
    let confirmationRef = answered.sentMessageIndex?.last { $0.guid == confirmations.first?.dbGuid }
    try expect(confirmationRef?.messageKind == .reply, "the confirmation send is indexed with kind reply")
    try expect(confirmationRef?.threadKey == "probe", "the confirmation send is indexed under the owning thread")

    backend.release()
    let final = try await waitForSteeringState(stores) { state in
        state.thread(forKey: "probe")?.activeJob == nil
    }
    try expect(final.thread(forKey: "probe")?.threadStatus == .idle, "the finished turn returns the thread to idle")
    try expect(sink.repliesSnapshot().contains { $0.text.contains("Callback completed with blue.") }, "the resumed turn sends its final answer")
}

/// Task 1 tick-side expiry: the timeout text for a pending callback is
/// tagged with the owning thread's name and indexed with kind question.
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
    try expect(timeoutRef?.messageKind == .question, "the timeout notice is indexed with kind question")
    try expect(timeoutRef?.threadKey == "busy", "the timeout notice is indexed under the owning thread")
    try expect(final.pendingInteractiveCallback == nil, "the expired callback is cleared")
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

final class SteeringUnusedCodexBackend: CodexBackend {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: "thread-steering-unused", stdout: "", stderr: "", args: [], outputPath: "")
    }
}

func waitForSteeringState(_ stores: RuntimeStores, timeout: TimeInterval = 10, condition: (BridgeState) -> Bool) async throws -> BridgeState {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let state = try stores.state.load()
        if condition(state) { return state }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    throw TestFailure(description: "Timed out waiting for steering state condition")
}
