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
    try testRunningThreadKeysSurviveTtlExpiry()
    try testEnforceThreadCapEvictsOldestNonPinned()
    try testEnforceThreadCapProtectsJustCreatedThread()
    try testLegacyMigrationNormalizesTimestamps()
    try testClosedMainThreadClearsSessionMirror()
    try testExpireIdleThreadsSkipsRunningAndPinned()
    try testSentMessageIndexDedupesAndTrims()
    try testThreadMergeUnionsAndPrefersNewestActivity()
    try testThreadMergeTombstoneWins()
    try testSentMessageIndexMergePrunesAfterUnion()
    try testThreadMergeReopensWhenCloseIsOlderThanLiveActivity()
    try testThreadMergeBothClosedStaysClosed()
    try testConcurrentSaveRederivesLegacyMirrorsFromMergedRegistry()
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
    try expect(config.codex.effectiveThreadTtlMs == BridgeConstants.defaultThreadTtlMs, "threadTtl defaults to the 12h sticky-continuity lifetime")
    try expect(BridgeConstants.defaultThreadTtlMs == 12 * 60 * 60 * 1_000, "primary thread lifetime is 12 hours")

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
    state.upsertThread(thread)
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
        state.upsertThread(thread)
    }
    try expect(state.runningThreadKeys() == Set(["a", "b"]), "running keys reported")
    state.enforceThreadCap(maxThreads: 1, now: now)
    try expect(state.liveThreads(now: now).count == 2, "running threads are never evicted by the cap")
}

func testRunningThreadKeysSurviveTtlExpiry() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    var thread = BridgeThread.forTesting(key: "long-job")
    thread.expiresAt = "2026-07-03T11:00:00.000Z" // TTL already passed mid-job
    thread.activeJob = ActiveJob.forTesting(jobId: "job-long", threadKey: "long-job")
    thread.status = ThreadStatus.running.rawValue
    state.upsertThread(thread)

    try expect(!state.liveThreads(now: now).contains { $0.key == "long-job" }, "TTL expiry drops the thread from liveThreads")
    // drainQueue blocks a promptBatch while runningThreadKeys() contains its
    // threadKey: the expired-but-running key must stay in the set, or a queued
    // batch for the same key would pass gating and clobber the in-flight job.
    try expect(state.runningThreadKeys().contains("long-job"), "a thread whose TTL passed mid-job still counts as running, keeping its queued batches blocked")

    state.threads = (state.threads ?? []).map { thread in
        var copy = thread
        copy.closedAt = DateCodec.iso(now)
        return copy
    }
    try expect(state.runningThreadKeys().isEmpty, "a closed thread never counts as running, even with a stale job attached")
}

func testEnforceThreadCapProtectsJustCreatedThread() throws {
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    func seededRegistry() -> BridgeState {
        var state = defaultBridgeState()
        for key in ["run-a", "run-b"] {
            var thread = BridgeThread.forTesting(key: key)
            thread.activeJob = ActiveJob.forTesting(jobId: "job-\(key)", threadKey: key)
            thread.status = ThreadStatus.running.rawValue
            state.upsertThread(thread)
        }
        var pinnedThread = BridgeThread.forTesting(key: "pinned")
        pinnedThread.pinned = true
        state.upsertThread(pinnedThread)
        state.upsertThread(BridgeThread.forTesting(key: "fresh")) // just created, still job-less
        return state
    }

    var unprotected = seededRegistry()
    unprotected.enforceThreadCap(maxThreads: 1, now: now)
    try expect(unprotected.thread(forKey: "fresh")?.closedAt != nil, "without protection the just-created thread is the only evictable candidate and gets tombstoned")

    var protectedState = seededRegistry()
    protectedState.enforceThreadCap(maxThreads: 1, now: now, protecting: ["fresh"])
    try expect(protectedState.thread(forKey: "fresh")?.closedAt == nil, "protecting the just-created key keeps it alive when everything else is pinned or running")
    try expect(protectedState.thread(forKey: "run-a")?.closedAt == nil, "first running thread still survives")
    try expect(protectedState.thread(forKey: "run-b")?.closedAt == nil, "second running thread still survives")
    try expect(protectedState.thread(forKey: "pinned")?.closedAt == nil, "pinned thread still survives")
}

func testLegacyMigrationNormalizesTimestamps() throws {
    var state = defaultBridgeState()
    state.codexSession = CodexSessionState(
        sessionId: "sess-1",
        startedAt: "2026-07-01T00:00:00Z",
        lastPromptAt: "2026-07-02T10:00:00Z",
        expiresAt: "2026-07-03T16:00:00Z"
    )
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: now)
    let main = state.thread(forKey: "main")
    try expect(main?.createdAt == "2026-07-01T00:00:00.000Z", "legacy non-fractional createdAt is normalized to DateCodec form")
    try expect(main?.lastActivityAt == "2026-07-02T10:00:00.000Z", "legacy non-fractional lastActivityAt is normalized so lexicographic sorts stay time-ordered")
    try expect(main?.expiresAt == "2026-07-03T16:00:00.000Z", "legacy non-fractional expiresAt is normalized")
}

func testEnforceThreadCapEvictsOldestNonPinned() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    var oldest = BridgeThread.forTesting(key: "oldest")
    oldest.lastActivityAt = "2026-07-03T09:00:00.000Z"
    var pinnedThread = BridgeThread.forTesting(key: "pinned")
    pinnedThread.lastActivityAt = "2026-07-03T08:00:00.000Z"
    pinnedThread.pinned = true
    var newest = BridgeThread.forTesting(key: "newest")
    newest.lastActivityAt = "2026-07-03T11:00:00.000Z"
    for thread in [oldest, pinnedThread, newest] { state.upsertThread(thread) }

    state.enforceThreadCap(maxThreads: 2, now: now)

    try expect(state.thread(forKey: "oldest")?.closedAt != nil, "oldest non-pinned idle thread is evicted first")
    try expect(state.thread(forKey: "pinned")?.closedAt == nil, "pinned thread survives despite oldest activity")
    try expect(state.thread(forKey: "newest")?.closedAt == nil, "newest thread survives")
    try expect(state.liveThreads(now: now).count == 2, "cap arithmetic tombstones exactly down to maxThreads")
}

func testClosedMainThreadClearsSessionMirror() throws {
    var state = defaultBridgeState()
    state.codexSession = CodexSessionState(sessionId: "sess-1", expiresAt: "2026-07-03T16:00:00.000Z")
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: now)
    try expect(state.codexSession.sessionId == "sess-1", "live main mirrors its session id")

    state.closeThread(key: "main", now: now)

    try expect(state.codexSession.sessionId == nil, "closed main stops advertising a resumable session")
    try expect(state.codexSession.expiresAt == nil, "closed main clears the mirrored expiry")
}

func testExpireIdleThreadsSkipsRunningAndPinned() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    var idleExpired = BridgeThread.forTesting(key: "idle-expired")
    idleExpired.expiresAt = "2026-07-03T11:00:00.000Z"
    var runningExpired = BridgeThread.forTesting(key: "running-expired")
    runningExpired.expiresAt = "2026-07-03T11:00:00.000Z"
    runningExpired.activeJob = ActiveJob.forTesting(jobId: "job-r", threadKey: "running-expired")
    var pinnedExpired = BridgeThread.forTesting(key: "pinned-expired")
    pinnedExpired.expiresAt = "2026-07-03T11:00:00.000Z"
    pinnedExpired.pinned = true
    for thread in [idleExpired, runningExpired, pinnedExpired] { state.upsertThread(thread) }

    state.expireIdleThreads(now: now)

    try expect(state.thread(forKey: "idle-expired")?.closedAt != nil, "expired idle thread is tombstoned")
    try expect(state.thread(forKey: "running-expired")?.closedAt == nil, "running thread is never expired")
    try expect(state.thread(forKey: "pinned-expired")?.closedAt == nil, "pinned thread never expires")
}

func testSentMessageIndexDedupesAndTrims() throws {
    var state = defaultBridgeState()
    for index in 0..<maxSentMessageIndexEntries {
        state.appendSentMessageRef(SentMessageRef(guid: "g\(index)", threadKey: "a", sentAt: "2026-07-03T00:00:00.000Z", kind: .reply))
    }
    state.appendSentMessageRef(SentMessageRef(guid: "g0", threadKey: "b", sentAt: "2026-07-03T01:00:00.000Z", kind: .reply))
    try expect(state.sentMessageIndex?.count == maxSentMessageIndexEntries, "re-appending an existing guid dedupes instead of growing")
    try expect(state.threadKey(forSentGuid: "g0") == "b", "latest append wins for a re-sent guid")

    state.appendSentMessageRef(SentMessageRef(guid: "fresh", threadKey: "c", sentAt: "2026-07-03T02:00:00.000Z", kind: .progress))
    try expect(state.sentMessageIndex?.count == maxSentMessageIndexEntries, "cap holds after overflow")
    try expect(state.threadKey(forSentGuid: "g1") == nil, "oldest entry is trimmed on overflow")
    try expect(state.threadKey(forSentGuid: "fresh") == "c", "new entry survives the trim")
}

func testThreadMergeUnionsAndPrefersNewestActivity() throws {
    var incoming = BridgeThread.forTesting(key: "blog")
    incoming.lastActivityAt = "2026-07-03T12:00:00.000Z"
    incoming.summary = "newer"
    var existing = incoming
    existing.lastActivityAt = "2026-07-03T11:00:00.000Z"
    existing.summary = "older"
    existing.codexThreadId = "sess-9"
    var other = BridgeThread.forTesting(key: "desktop")
    other.lastActivityAt = "2026-07-03T10:00:00.000Z"
    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing, other])
    try expect(merged.count == 2, "union by key")
    let blog = merged.first { $0.key == "blog" }
    try expect(blog?.summary == "newer", "newest lastActivityAt wins field-wise")
    try expect(blog?.codexThreadId == "sess-9", "nil fields backfill from the older side")
}

func testThreadMergeTombstoneWins() throws {
    var incoming = BridgeThread.forTesting(key: "blog")
    incoming.lastActivityAt = "2026-07-03T11:30:00.000Z"   // older writer still active
    incoming.activeJob = ActiveJob.forTesting(jobId: "job-1", threadKey: "blog")
    incoming.status = ThreadStatus.running.rawValue
    var existing = BridgeThread.forTesting(key: "blog")
    existing.lastActivityAt = "2026-07-03T11:00:00.000Z"
    existing.closedAt = "2026-07-03T12:00:00.000Z"          // newer close
    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing])
    try expect(merged.first?.closedAt != nil, "a close newer than the other side's activity persists")
    try expect(merged.first?.activeJob == nil, "a winning tombstone clears the active job")
    try expect(merged.first?.threadStatus == .idle, "a winning tombstone resets status to idle")
}

func testThreadMergeReopensWhenCloseIsOlderThanLiveActivity() throws {
    var incoming = BridgeThread.forTesting(key: "blog")
    incoming.lastActivityAt = "2026-07-03T12:00:00.000Z"   // live side, newer activity
    var existing = BridgeThread.forTesting(key: "blog")
    existing.lastActivityAt = "2026-07-03T10:00:00.000Z"
    existing.closedAt = "2026-07-03T11:00:00.000Z"          // close predates live activity
    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing])
    try expect(merged.first?.closedAt == nil, "a close older than the live side's activity reopens the thread")
}

func testThreadMergeBothClosedStaysClosed() throws {
    var incoming = BridgeThread.forTesting(key: "blog")
    incoming.lastActivityAt = "2026-07-03T12:00:00.000Z"
    incoming.closedAt = "2026-07-03T09:00:00.000Z"
    var existing = BridgeThread.forTesting(key: "blog")
    existing.lastActivityAt = "2026-07-03T11:00:00.000Z"
    existing.closedAt = "2026-07-03T08:00:00.000Z"
    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing])
    try expect(merged.first?.closedAt != nil, "when both sides agree the thread is closed it stays closed")
}

func testConcurrentSaveRederivesLegacyMirrorsFromMergedRegistry() throws {
    let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("MessagesCodexBridgeTests")
        .appendingPathComponent(UUID().uuidString)
    let store = JSONFileStore<BridgeState>(url: dir.appendingPathComponent("state.json")) { defaultBridgeState() }

    var onDisk = defaultBridgeState()
    var running = BridgeThread.forTesting(key: "blog")
    running.lastActivityAt = "2026-07-03T11:00:00.000Z"
    running.activeJob = ActiveJob.forTesting(jobId: "job-1", threadKey: "blog")
    running.status = ThreadStatus.running.rawValue
    onDisk.upsertThread(running)
    try store.save(onDisk)

    // A stale writer that saw the thread before its job started: older
    // activity stamp, no job, and a nil top-level mirror.
    var staleCopy = running
    staleCopy.lastActivityAt = "2026-07-03T10:00:00.000Z"
    staleCopy.activeJob = nil
    staleCopy.status = ThreadStatus.idle.rawValue
    var staleWriter = defaultBridgeState()
    staleWriter.threads = [staleCopy]
    try store.save(staleWriter)

    let merged = try store.load()
    try expect(merged.thread(forKey: "blog")?.activeJob?.jobId == "job-1", "registry keeps the running job from the newer side")
    try expect(merged.activeJob?.jobId == "job-1", "legacy activeJob mirror is re-derived from the merged registry, not merged independently")
}

func testSentMessageIndexMergePrunesAfterUnion() throws {
    let older = (0..<maxSentMessageIndexEntries).map { index -> SentMessageRef in
        let minute = String(format: "%02d", index % 60)
        let hour = String(format: "%02d", index / 60)
        return SentMessageRef(guid: "g\(index)", threadKey: "a", sentAt: "2026-07-03T\(hour):\(minute):00.000Z", kind: .reply)
    }
    let newer = [SentMessageRef(guid: "new", threadKey: "b", sentAt: "2026-07-03T23:00:00.000Z", kind: .reply)]
    let merged = mergeSentMessageIndexForTesting(incoming: newer, existing: older)
    try expect(merged.count == maxSentMessageIndexEntries, "cap enforced after union")
    try expect(merged.contains { $0.guid == "new" }, "newest entry survives")
    try expect(!merged.contains { $0.guid == "g0" }, "oldest entry pruned after union")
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

extension MessageItem {
    static func forTesting(rowId: Int64, guid: String, text: String) -> MessageItem {
        MessageItem(rowId: rowId, guid: guid, text: text, handleId: "+15206099095", service: "iMessage", receivedAt: "2026-07-03T12:00:00.000Z", attachments: [])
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
