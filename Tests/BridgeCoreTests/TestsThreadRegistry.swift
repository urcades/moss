@testable import BridgeCore
import Foundation

func runThreadRegistryTests() throws {
    try testBridgeTimeSliceUsesFixedNewYorkBoundaries()
    try testBridgeTimeSliceHandlesYearAndDSTTransitions()
    try testThreadPolicyConfigDefaultsAndValidation()
    try testThreadKeySlugGeneration()
    try testBridgeThreadStatusTypedView()
    try testThreadLivenessAndExpiry()
    try testLegacyStateMigratesToMainThread()
    try testUpsertThreadSyncsLegacyMirrors()
    try testRunningThreadKeys()
    try testRunningThreadKeysSurviveTtlExpiry()
    try testLegacyMigrationNormalizesTimestamps()
    try testClosedMainThreadClearsSessionMirror()
    try testExpireIdleThreadsSkipsRunningAndPinned()
    try testSentMessageIndexDedupesAndTrims()
    try testThreadMergeUnionsAndPrefersNewestActivity()
    try testThreadMergePreservesFixedTimeSliceIdentityAndBoundary()
    try testThreadMergeTombstoneWins()
    try testSentMessageIndexMergePrunesAfterUnion()
    try testThreadMergeReopensWhenCloseIsOlderThanLiveActivity()
    try testThreadMergeBothClosedStaysClosed()
    try testConcurrentSaveRederivesLegacyMirrorsFromMergedRegistry()
}

func testBridgeTimeSliceUsesFixedNewYorkBoundaries() throws {
    let beforeDay = bridgeTimeSlice(containing: DateCodec.parse("2026-07-12T09:59:59.000Z")!)
    try expect(beforeDay.id == "slice-2026-07-11-night", "before 6am belongs to the night that began the prior evening")
    try expect(beforeDay.title == "July 11 (Night)", "overnight title uses the evening start date")
    try expect(DateCodec.iso(beforeDay.startsAt) == "2026-07-11T22:00:00.000Z", "summer night starts at 6pm New York time")
    try expect(DateCodec.iso(beforeDay.endsAt) == "2026-07-12T10:00:00.000Z", "summer night ends at 6am New York time")

    let day = bridgeTimeSlice(containing: DateCodec.parse("2026-07-12T10:00:00.000Z")!)
    try expect(day.id == "slice-2026-07-12-day", "6am starts the dated day slice")
    try expect(day.title == "July 12 (Day)", "day title is stable English copy")
    try expect(DateCodec.iso(day.endsAt) == "2026-07-12T22:00:00.000Z", "day ends at 6pm New York time")

    let night = bridgeTimeSlice(containing: DateCodec.parse("2026-07-12T22:00:00.000Z")!)
    try expect(night.id == "slice-2026-07-12-night", "6pm starts the dated night slice")
    try expect(night.title == "July 12 (Night)", "night title uses its evening date")
}

func testBridgeTimeSliceHandlesYearAndDSTTransitions() throws {
    let newYearNight = bridgeTimeSlice(containing: DateCodec.parse("2027-01-01T04:00:00.000Z")!)
    try expect(newYearNight.id == "slice-2026-12-31-night", "after-midnight New Year hours stay in the prior year's night")
    try expect(newYearNight.title == "December 31 (Night)", "year rollover does not leak into the display title")

    let spring = bridgeTimeSlice(containing: DateCodec.parse("2026-03-08T05:00:00.000Z")!)
    try expect(spring.id == "slice-2026-03-07-night", "spring-forward early morning uses the prior evening")
    try expect(Int(spring.endsAt.timeIntervalSince(spring.startsAt)) == 11 * 60 * 60, "spring-forward night follows civil boundaries and lasts 11 elapsed hours")

    let fall = bridgeTimeSlice(containing: DateCodec.parse("2026-11-01T05:00:00.000Z")!)
    try expect(fall.id == "slice-2026-10-31-night", "fall-back early morning uses the prior evening")
    try expect(Int(fall.endsAt.timeIntervalSince(fall.startsAt)) == 13 * 60 * 60, "fall-back night follows civil boundaries and lasts 13 elapsed hours")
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
    try expect(config.codex.effectiveThreadTtlMs == BridgeConstants.defaultThreadTtlMs, "legacy threadTtl remains decodable with its 12h default")
    try expect(BridgeConstants.defaultThreadTtlMs == 12 * 60 * 60 * 1_000, "primary thread lifetime is 12 hours")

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
    try expect(state.oldestRunningJob?.jobId == "job-1", "oldestRunningJob exposes the running thread's job")
    _ = state.updateThread(key: "blog", now: now) { $0.activeJob = nil; $0.status = ThreadStatus.idle.rawValue }
    try expect(state.oldestRunningJob == nil, "oldestRunningJob clears when no thread is running")
}

func testRunningThreadKeys() throws {
    var state = defaultBridgeState()
    for key in ["a", "b"] {
        var thread = BridgeThread.forTesting(key: key)
        thread.status = ThreadStatus.running.rawValue
        thread.activeJob = ActiveJob.forTesting(jobId: "job-\(key)", threadKey: key)
        state.upsertThread(thread)
    }
    try expect(state.runningThreadKeys() == Set(["a", "b"]), "running keys reported")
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

func testClosedMainThreadClearsSessionMirror() throws {
    var state = defaultBridgeState()
    state.codexSession = CodexSessionState(sessionId: "sess-1", expiresAt: "2026-07-03T16:00:00.000Z")
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    state.migrateLegacySessionToThreadRegistryIfNeeded(recipient: "+15206099095", service: "iMessage", now: now)
    try expect(state.codexSession.sessionId == nil, "migration nils the legacy session carrier")
    try expect(state.primarySessionThread?.codexThreadId == "sess-1", "live main is the primary session thread")

    state.closeThread(key: "main", now: now)

    try expect(state.primarySessionThread == nil, "closed main stops advertising a resumable session")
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

func testThreadMergePreservesFixedTimeSliceIdentityAndBoundary() throws {
    var incoming = BridgeThread.forTesting(key: "slice-2026-07-03-day")
    incoming.lastActivityAt = "2026-07-03T13:00:00.000Z"
    incoming.expiresAt = "2026-07-04T01:00:00.000Z" // stale sliding-TTL writer
    var existing = incoming
    existing.lastActivityAt = "2026-07-03T12:00:00.000Z"
    existing.timeSliceId = "slice-2026-07-03-day"
    existing.expiresAt = "2026-07-03T22:00:00.000Z"

    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing]).first
    try expect(merged?.timeSliceId == "slice-2026-07-03-day", "a stale writer cannot erase persisted time-slice identity")
    try expect(merged?.expiresAt == "2026-07-03T22:00:00.000Z", "a stale sliding TTL cannot extend the fixed slice boundary")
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
    try expect(merged.oldestRunningJob?.jobId == "job-1", "oldestRunningJob reflects the merged registry")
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
