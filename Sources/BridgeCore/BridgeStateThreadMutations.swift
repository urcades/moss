import Foundation

extension BridgeState {
    package func thread(forKey key: String) -> BridgeThread? {
        threads?.first { $0.key == key }
    }

    package func liveThreads(now: Date) -> [BridgeThread] {
        (threads ?? []).filter { $0.isLive(now: now) }
    }

    /// A thread is running iff it has an active job and is not closed. TTL
    /// expiry is deliberately ignored: a thread whose `expiresAt` passes
    /// mid-job must keep holding its concurrency slot, or queued batches for
    /// the same key would pass drainQueue gating and clobber the running job.
    package func runningThreadKeys() -> Set<String> {
        Set(runningThreads().map(\.key))
    }

    /// Threads currently running a job, oldest job first. Status renderers
    /// use `oldestRunningJob` where legacy output showed the singular
    /// "Active job" — the same value the retired mirror field held.
    package func runningThreads() -> [BridgeThread] {
        (threads ?? [])
            .filter { $0.activeJob != nil && $0.closedAt == nil }
            .sorted { ($0.activeJob?.startedAt ?? "") < ($1.activeJob?.startedAt ?? "") }
    }

    package var oldestRunningJob: ActiveJob? {
        runningThreads().first?.activeJob
    }

    /// The thread singular session renderers report: the migrated "main"
    /// thread while it is open, otherwise the most recently active open
    /// thread. Nil when no open thread remains, so /codex open and /codex
    /// history stop advertising a resumable session.
    package var primarySessionThread: BridgeThread? {
        let open = (threads ?? []).filter { $0.closedAt == nil }
        return open.first { $0.key == "main" } ?? open.max { $0.lastActivityAt < $1.lastActivityAt }
    }

    /// Replaces or appends a thread as-is: the caller owns every timestamp,
    /// which is what migration and concurrent-save merge code rely on.
    package mutating func upsertThread(_ thread: BridgeThread) {
        var registry = threads ?? []
        if let index = registry.firstIndex(where: { $0.key == thread.key }) {
            registry[index] = thread
        } else {
            registry.append(thread)
        }
        threads = registry
    }

    /// Stamps `lastActivityAt` after the closure runs — any value the closure
    /// assigns to it is overwritten. Code that must preserve caller-supplied
    /// timestamps (merge, migration) should use `upsertThread` instead.
    @discardableResult
    package mutating func updateThread(key: String, now: Date, _ update: (inout BridgeThread) -> Void) -> BridgeThread? {
        guard var registry = threads, let index = registry.firstIndex(where: { $0.key == key }) else { return nil }
        update(&registry[index])
        registry[index].lastActivityAt = DateCodec.iso(now)
        threads = registry
        return registry[index]
    }

    package mutating func closeThread(key: String, now: Date) {
        _ = updateThread(key: key, now: now) { thread in
            thread.closedAt = DateCodec.iso(now)
            thread.activeJob = nil
            thread.status = ThreadStatus.idle.rawValue
        }
    }

    package mutating func expireIdleThreads(now: Date) {
        guard var registry = threads else { return }
        for index in registry.indices where registry[index].activeJob == nil
            && registry[index].closedAt == nil
            && registry[index].isExpired(now: now) {
            registry[index].closedAt = DateCodec.iso(now)
        }
        threads = registry
    }

    package mutating func appendSentMessageRef(_ ref: SentMessageRef) {
        var index = sentMessageIndex ?? []
        index.removeAll { $0.guid == ref.guid }
        index.append(ref)
        if index.count > maxSentMessageIndexEntries {
            index.removeFirst(index.count - maxSentMessageIndexEntries)
        }
        sentMessageIndex = index
    }

    package func threadKey(forSentGuid guid: String) -> String? {
        sentMessageIndex?.last { $0.guid == guid }?.threadKey
    }

    /// One-time migration of the legacy singular state fields into the
    /// thread registry. This is the only code allowed to read
    /// `activeJob`/`pendingBatch`/`codexSession.sessionId` off `BridgeState`;
    /// after it runs the legacy fields are nil and never maintained again.
    package mutating func migrateLegacySessionToThreadRegistryIfNeeded(recipient: String, service: String, now: Date) {
        // The fold runs even for already-migrated states: an older repair
        // build could stage a replay into the legacy singular slot on a
        // registry state, and nothing folds it steady-state anymore.
        foldLegacyPendingBatchIfNeeded()
        guard threads == nil else {
            activeJob = nil
            codexSession.sessionId = nil
            codexSession.expiresAt = nil
            return
        }
        let hasLegacySession = (codexSession.sessionId?.isEmpty == false)
        guard hasLegacySession || activeJob != nil else {
            threads = []
            return
        }
        var main = BridgeThread(
            key: "main",
            displayName: "main",
            recipient: activeJob?.recipient ?? recipient,
            service: activeJob?.service ?? service,
            codexThreadId: codexSession.sessionId,
            createdAt: normalizedIsoTimestamp(codexSession.startedAt) ?? DateCodec.iso(now),
            lastActivityAt: normalizedIsoTimestamp(codexSession.lastPromptAt) ?? DateCodec.iso(now),
            expiresAt: normalizedIsoTimestamp(codexSession.expiresAt)
        )
        if var job = activeJob {
            job.threadKey = "main"
            main.activeJob = job
            main.status = ThreadStatus.running.rawValue
        }
        threads = [main]
        activeJob = nil
        // sessionId/expiresAt now live on the registry thread; the remaining
        // codexSession timestamps (lastPromptAt et al.) stay live diagnostics.
        codexSession.sessionId = nil
        codexSession.expiresAt = nil
    }
}

/// Re-emits a legacy timestamp through DateCodec so non-fractional stamps
/// ("...T12:00:00Z") can't mis-order lexicographic comparisons against
/// fractional ones ("...T12:00:00.000Z") in mirror/cap sorts. Unparseable
/// values fall back to the raw string.
private func normalizedIsoTimestamp(_ raw: String?) -> String? {
    guard let raw else { return nil }
    return DateCodec.parse(raw).map(DateCodec.iso) ?? raw
}
