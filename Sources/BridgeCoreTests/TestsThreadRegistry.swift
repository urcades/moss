import BridgeCore
import Foundation

func runThreadRegistryTests() throws {
    try testThreadPolicyConfigDefaultsAndValidation()
    try testThreadKeySlugGeneration()
    try testBridgeThreadStatusTypedView()
    try testThreadLivenessAndExpiry()
    try testLegacyStateMigratesToMainThread()
    try testUpsertThreadSyncsLegacyMirrors()
    try testRunningThreadKeysAndCap()
}

func testThreadKeySlugGeneration() throws {
    try expect(threadKeySlug(from: "Fix the blog header!", existingKeys: []) == "fix-the-blog-header", "slug should kebab-case and strip punctuation")
    try expect(threadKeySlug(from: "Fix the blog header!", existingKeys: ["fix-the-blog-header"]) == "fix-the-blog-header-2", "collision appends counter")
    try expect(threadKeySlug(from: "", existingKeys: []) == "task", "empty preview falls back to task")
    try expect(threadKeySlug(from: String(repeating: "long ", count: 30), existingKeys: []).count <= 32, "slug capped at 32 chars")
    try expect(threadKeySlug(from: "Desktop", existingKeys: []) == "desktop-2", "reserved keys get suffixed")
    let longWord = String(repeating: "a", count: 40)
    try expect(threadKeySlug(from: longWord, existingKeys: []) == String(repeating: "a", count: 32), "over-cap single word keeps its prefix, not the task fallback")
}

func testBridgeThreadStatusTypedView() throws {
    var thread = BridgeThread.forTesting(key: "t1")
    thread.status = ThreadStatus.running.rawValue
    try expect(thread.threadStatus == .running, "typed view reads raw status")
    try expect(BridgeThread.forTesting(key: "x").threadStatus == .idle, "default status is idle")
    thread.status = "someFutureStatus"
    try expect(thread.threadStatus == .idle, "unknown raw status falls back to idle")
}

func testThreadLivenessAndExpiry() throws {
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    var thread = BridgeThread.forTesting(key: "t1")
    thread.expiresAt = "2026-07-03T11:59:00.000Z"
    try expect(thread.isExpired(now: now), "past expiresAt is expired")
    thread.pinned = true
    try expect(!thread.isExpired(now: now), "pinned threads never expire")
    thread.pinned = nil
    thread.closedAt = "2026-07-03T10:00:00.000Z"
    try expect(!thread.isLive(now: now), "closed thread is not live")
}

func testThreadPolicyConfigDefaultsAndValidation() throws {
    let root = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    let paths = RuntimePaths.current(
        projectRoot: root,
        environment: [
            "MESSAGES_LLM_BRIDGE_HOME": root.appendingPathComponent("app-support").path,
            "MESSAGES_LLM_BRIDGE_LOG_DIR": root.appendingPathComponent("logs").path,
            "MESSAGES_LLM_BRIDGE_LAUNCH_AGENTS_DIR": root.appendingPathComponent("launch-agents").path,
            "CODEX_HOME": root.appendingPathComponent(".codex").path
        ]
    )
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.effectiveMaxConcurrentThreads == 3, "default maxConcurrentThreads should be 3")
    try expect(config.codex.effectiveMaxThreads == 12, "default maxThreads should be 12")
    try expect(config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs) == config.sessionTtlMs, "threadTtl falls back to sessionTtlMs")

    config.codex.maxConcurrentThreads = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "maxConcurrentThreads=0 must fail validation")
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.maxConcurrentThreads"), "maxConcurrentThreads validation error names the field")
    }

    config.codex.maxConcurrentThreads = 3
    config.codex.maxThreads = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "maxThreads=0 must fail validation")
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.maxThreads"), "maxThreads validation error names the field")
    }

    config.codex.maxThreads = 12
    config.codex.threadTtlMs = 0
    do {
        try validateConfig(config)
        throw TestFailure(description: "threadTtlMs=0 must fail validation")
    } catch StoreError.validation(let message) {
        try expect(message.contains("codex.threadTtlMs"), "threadTtlMs validation error names the field")
    }
}

func testLegacyStateMigratesToMainThread() throws {
    var state = defaultBridgeState()
    state.codexSession = CodexSessionState(sessionId: "sess-1", startedAt: "2026-07-01T00:00:00.000Z", expiresAt: "2026-07-03T16:00:00.000Z")
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: now)
    try expect(state.threads?.count == 1, "migration creates exactly one thread")
    let main = state.threads?.first
    try expect(main?.key == "main", "migrated thread is named main")
    try expect(main?.codexThreadId == "sess-1", "session id carries over")
    try expect(main?.expiresAt == "2026-07-03T16:00:00.000Z", "TTL carries over")
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: now)
    try expect(state.threads?.count == 1, "migration must be idempotent")
}

func testUpsertThreadSyncsLegacyMirrors() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    var thread = BridgeThread.forTesting(key: "blog")
    thread.activeJob = ActiveJob.forTesting(jobId: "job-1", threadKey: "blog")
    thread.status = ThreadStatus.running.rawValue
    state.upsertThread(thread, now: now)
    try expect(state.activeJob?.jobId == "job-1", "legacy activeJob mirrors the running thread's job")
    _ = state.updateThread(key: "blog", now: now) { $0.activeJob = nil; $0.status = ThreadStatus.idle.rawValue }
    try expect(state.activeJob == nil, "mirror clears when no thread is running")
}

func testRunningThreadKeysAndCap() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    for key in ["a", "b"] {
        var thread = BridgeThread.forTesting(key: key)
        thread.status = ThreadStatus.running.rawValue
        thread.activeJob = ActiveJob.forTesting(jobId: "job-\(key)", threadKey: key)
        state.upsertThread(thread, now: now)
    }
    try expect(state.runningThreadKeys(now: now) == Set(["a", "b"]), "running keys reported")
    state.enforceThreadCap(maxThreads: 1, now: now)
    try expect(state.liveThreads(now: now).count == 2, "running threads are never evicted by the cap")
}

extension BridgeThread {
    static func forTesting(key: String, recipient: String = "+15206099095", service: String = "iMessage") -> BridgeThread {
        BridgeThread(
            key: key,
            displayName: key,
            recipient: recipient,
            service: service,
            createdAt: "2026-07-03T00:00:00.000Z",
            lastActivityAt: "2026-07-03T00:00:00.000Z"
        )
    }
}

extension ActiveJob {
    static func forTesting(jobId: String, threadKey: String? = nil) -> ActiveJob {
        var job = ActiveJob(
            jobId: jobId, guid: nil, rowId: nil, type: "promptBatch",
            receivedAt: "2026-07-03T00:00:00.000Z", promptPreview: "test",
            recipient: "+15206099095", service: "iMessage",
            startedAt: "2026-07-03T00:00:00.000Z", lastProgressAt: nil,
            lastUserUpdateAt: nil, lastEventAt: nil, codexPid: nil,
            codexSessionId: nil, outputPath: nil, sessionLogPath: nil,
            status: ActiveJobStatus.running.rawValue, lastObservedSummary: nil,
            permissionRecoveryAttempts: nil, waitingForPermissionSince: nil,
            lastPermissionEventId: nil
        )
        job.threadKey = threadKey
        return job
    }
}
