import Foundation

extension BridgeState {
    public func thread(forKey key: String) -> BridgeThread? {
        threads?.first { $0.key == key }
    }

    public func liveThreads(now: Date) -> [BridgeThread] {
        (threads ?? []).filter { $0.isLive(now: now) }
    }

    public func runningThreadKeys(now: Date) -> Set<String> {
        Set(liveThreads(now: now).filter { $0.activeJob != nil }.map(\.key))
    }

    /// Replaces or appends a thread as-is: the caller owns every timestamp,
    /// which is what migration and concurrent-save merge code rely on.
    public mutating func upsertThread(_ thread: BridgeThread) {
        var registry = threads ?? []
        if let index = registry.firstIndex(where: { $0.key == thread.key }) {
            registry[index] = thread
        } else {
            registry.append(thread)
        }
        threads = registry
        syncLegacyMirrors()
    }

    /// Stamps `lastActivityAt` after the closure runs — any value the closure
    /// assigns to it is overwritten. Code that must preserve caller-supplied
    /// timestamps (merge, migration) should use `upsertThread` instead.
    @discardableResult
    public mutating func updateThread(key: String, now: Date, _ update: (inout BridgeThread) -> Void) -> BridgeThread? {
        guard var registry = threads, let index = registry.firstIndex(where: { $0.key == key }) else { return nil }
        update(&registry[index])
        registry[index].lastActivityAt = DateCodec.iso(now)
        threads = registry
        syncLegacyMirrors()
        return registry[index]
    }

    public mutating func closeThread(key: String, now: Date) {
        _ = updateThread(key: key, now: now) { thread in
            thread.closedAt = DateCodec.iso(now)
            thread.activeJob = nil
            thread.status = ThreadStatus.idle.rawValue
        }
    }

    public mutating func expireIdleThreads(now: Date) {
        guard var registry = threads else { return }
        for index in registry.indices where registry[index].activeJob == nil
            && registry[index].closedAt == nil
            && registry[index].isExpired(now: now) {
            registry[index].closedAt = DateCodec.iso(now)
        }
        threads = registry
        syncLegacyMirrors()
    }

    /// Keeps at most `maxThreads` live, non-pinned, non-running threads
    /// (oldest activity tombstoned first). Running threads are never evicted.
    public mutating func enforceThreadCap(maxThreads: Int, now: Date) {
        guard var registry = threads else { return }
        let evictable = registry.enumerated()
            .filter { $0.element.isLive(now: now) && $0.element.pinned != true && $0.element.activeJob == nil }
            .sorted { $0.element.lastActivityAt < $1.element.lastActivityAt }
        let liveCount = registry.filter { $0.isLive(now: now) }.count
        var toEvict = max(0, liveCount - maxThreads)
        for entry in evictable {
            guard toEvict > 0 else { break }
            registry[entry.offset].closedAt = DateCodec.iso(now)
            toEvict -= 1
        }
        threads = registry
        syncLegacyMirrors()
    }

    public mutating func appendSentMessageRef(_ ref: SentMessageRef) {
        var index = sentMessageIndex ?? []
        index.removeAll { $0.guid == ref.guid }
        index.append(ref)
        if index.count > maxSentMessageIndexEntries {
            index.removeFirst(index.count - maxSentMessageIndexEntries)
        }
        sentMessageIndex = index
    }

    public func threadKey(forSentGuid guid: String) -> String? {
        sentMessageIndex?.last { $0.guid == guid }?.threadKey
    }

    public mutating func migrateLegacySessionToThreadRegistryIfNeeded(recipient: String, service: String, now: Date) {
        guard threads == nil else { return }
        foldLegacyPendingBatchIfNeeded()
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
            createdAt: codexSession.startedAt ?? DateCodec.iso(now),
            lastActivityAt: codexSession.lastPromptAt ?? DateCodec.iso(now),
            expiresAt: codexSession.expiresAt
        )
        if var job = activeJob {
            job.threadKey = "main"
            main.activeJob = job
            main.status = ThreadStatus.running.rawValue
        }
        threads = [main]
        syncLegacyMirrors()
    }

    /// Registry is authoritative; legacy fields are derived so external
    /// tooling reading state.json keeps working through the transition.
    mutating func syncLegacyMirrors() {
        let running = (threads ?? [])
            .filter { $0.activeJob != nil && $0.closedAt == nil }
            .sorted { ($0.activeJob?.startedAt ?? "") < ($1.activeJob?.startedAt ?? "") }
        activeJob = running.first?.activeJob
        // Session mirror: prefer the migrated "main" thread; otherwise the
        // most recently active open thread, so legacy readers (/codex open,
        // /codex history, status) keep working for slug-keyed threads. When
        // no open thread remains, stop advertising a resumable session
        // (session-expiry checks resume on sessionId).
        let openThreads = (threads ?? []).filter { $0.closedAt == nil }
        let sessionSource = openThreads.first { $0.key == "main" }
            ?? openThreads.max { $0.lastActivityAt < $1.lastActivityAt }
        codexSession.sessionId = sessionSource?.codexThreadId
        codexSession.expiresAt = sessionSource?.expiresAt
    }
}
