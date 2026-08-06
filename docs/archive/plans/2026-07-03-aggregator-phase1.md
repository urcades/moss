> Status: Superseded by the completed 0.4.0 aggregator work and later fixed-slice routing.

# Aggregator Phase 1: Thread Registry, Concurrency, Tagging, Reply Anchoring

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the single-session/single-job model with a per-chat registry of named, concurrently running Codex threads, with tagged output and inline-reply anchoring.

**Architecture:** `BridgeState` gains a `threads` registry (authoritative) plus a `sentMessageIndex` mapping bridge-sent message GUIDs to thread keys. Legacy `activeJob`/`codexSession` become derived mirrors so external tooling (Doctor, mossctl, broker) keeps working. Inbound routing: inline-reply anchor → that thread; otherwise the pending "unrouted" batch becomes a new thread. Job execution becomes one task per thread, capped.

**Tech Stack:** Swift 6, zero third-party deps. Tests run via `swift run BridgeCoreTests` (custom runner — register each new test with one call in `Sources/BridgeCoreTests/BridgeCoreFocusedTests.swift` after the existing calls in `main()`). `swift test` is only a compile probe. Timestamps are ISO strings via `DateCodec.iso`/`DateCodec.parse`; new code takes injected `now: Date` parameters (never call `Date()` in library code).

**Spec:** `docs/superpowers/specs/2026-07-03-aggregator-dispatcher-design.md` (Phase 1 scope). Deliberate Phase 1 deviations from the spec's illustrative struct: `pendingInteractiveCallback` stays a global `BridgeState` field (it only gains per-thread function in Phase 2); tapback columns are read and skipped (they gain meaning in Phase 2).

**Documented Phase 1 descopes (from the final whole-branch review):**
- Doctor is NOT extended with registry counts (spec §12.4); the gate evidence
  for thread counts comes from `/status`'s `Threads: N live (M running)` line
  vs state.json. Doctor extension is Phase 2 work.
- Spec §11's anchor-miss notice line (a reply to an evicted/closed anchor
  falls through silently to a new thread) and the "second consecutive failure
  suggests /reset" hint are not implemented in Phase 1.

**Phase 2 carry-over note (from Task 5 review):** the tapback skip in
`processIncoming` logs at WARNING level via `logBridgeServiceWarning` — every
routine ❤️/👍 from a trusted sender writes a WARNING line. When Phase 2
replaces the skip with real tapback routing, drop the log or add an info-level
helper; don't ship the WARNING noise long-term.

Additional carry-overs (from the post-landing hardening review):

- Interactive-callback prompts ("Codex needs your input to continue: …") and
  recovery texts are currently sent untagged and unindexed — they never pass
  through `taggedText` or land in `sentMessageIndex`. Phase 2's question relay
  must tag + index them so users can anchor-reply to the question itself.
- `ThreadStatus.waitingForUser` is never assigned to `thread.status` yet (only
  the job's own status flips to `waitingForUser`). Phase 2 assigns it on the
  thread when relaying questions.
- Stream-publish jobs are blocked while ANY thread runs (`drainQueue` gates
  `.streamPublish` on a non-empty running set). Consider a deadline or
  per-destination scoping post-Phase 1 so a long Codex job can't starve
  publishes indefinitely.

**Conventions for every task:**
- New tests live in a new file `Sources/BridgeCoreTests/TestsThreadRegistry.swift` (Tasks 1–4) and `Sources/BridgeCoreTests/TestsAggregatorService.swift` (Tasks 5–11), registered in `BridgeCoreFocusedTests.main()`.
- Run a single suite with `swift run BridgeCoreTests`; expect `ALL TESTS PASSED` (the runner throws on first failure).
- Commit after each task with the message given in the task.

---

### Task 1: Config knobs

**Files:**
- Modify: `Sources/BridgeCore/Models.swift` (CodexConfig — find `public struct CodexConfig`)
- Modify: `Sources/BridgeCore/Stores.swift:199-202` (CodexConfig extension), `Sources/BridgeCore/Stores.swift:139-170` (validateConfig)
- Test: `Sources/BridgeCoreTests/TestsThreadRegistry.swift` (new)

- [ ] **Step 1: Write failing test**

```swift
import BridgeCore
import Foundation

func testThreadPolicyConfigDefaultsAndValidation() throws {
    let paths = RuntimePaths.forTesting() // reuse the helper other tests use; if absent, construct via the same pattern as TestsSharedFoundations.swift
    var config = defaultBridgeConfig(paths: paths)
    try expect(config.codex.effectiveMaxConcurrentThreads == 3, "default maxConcurrentThreads should be 3")
    try expect(config.codex.effectiveMaxThreads == 12, "default maxThreads should be 12")
    try expect(config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs) == config.sessionTtlMs, "threadTtl falls back to sessionTtlMs")
    config.codex.maxConcurrentThreads = 0
    do { try validateConfig(config); throw TestFailure(description: "maxConcurrentThreads=0 must fail validation") }
    catch let error as StoreError { _ = error }
}
```

Register in `main()`: `try testThreadPolicyConfigDefaultsAndValidation()`.

(Adapt the `RuntimePaths` construction to whatever pattern `TestsSharedFoundations.swift` actually uses — read that file first; do not invent a new fixture style.)

- [ ] **Step 2: Run `swift run BridgeCoreTests` — expect compile failure (missing members)**

- [ ] **Step 3: Implement**

In `CodexConfig` (Models.swift), add stored optionals (keeps JSON compatibility):

```swift
public var maxConcurrentThreads: Int?
public var maxThreads: Int?
public var threadTtlMs: Int?
```

Add them to the memberwise `init` with `= nil` defaults, matching the existing style.

In Stores.swift `public extension CodexConfig` (line ~199):

```swift
var effectiveMaxConcurrentThreads: Int { maxConcurrentThreads ?? 3 }
var effectiveMaxThreads: Int { maxThreads ?? 12 }
func effectiveThreadTtlMs(sessionTtlMs: Int) -> Int { threadTtlMs ?? sessionTtlMs }
```

In `validateConfig` add to the positive-value loop:

```swift
("codex.maxConcurrentThreads", config.codex.maxConcurrentThreads ?? 3),
("codex.maxThreads", config.codex.maxThreads ?? 12),
("codex.threadTtlMs", config.codex.threadTtlMs ?? config.sessionTtlMs),
```

- [ ] **Step 4: Run `swift run BridgeCoreTests` — expect pass; run `swift test` compile probe**

- [ ] **Step 5: Commit** — `feat: add thread policy config knobs (maxConcurrentThreads, maxThreads, threadTtlMs)`

---

### Task 2: ThreadRegistry types

**Files:**
- Create: `Sources/BridgeCore/ThreadRegistry.swift`
- Test: `Sources/BridgeCoreTests/TestsThreadRegistry.swift`

- [ ] **Step 1: Write failing tests**

```swift
func testThreadKeySlugGeneration() throws {
    try expect(threadKeySlug(from: "Fix the blog header!", existingKeys: []) == "fix-the-blog-header", "slug should kebab-case and strip punctuation")
    try expect(threadKeySlug(from: "Fix the blog header!", existingKeys: ["fix-the-blog-header"]) == "fix-the-blog-header-2", "collision appends counter")
    try expect(threadKeySlug(from: "", existingKeys: []) == "task", "empty preview falls back to task")
    try expect(threadKeySlug(from: String(repeating: "long ", count: 30), existingKeys: []).count <= 32, "slug capped at 32 chars")
}

func testBridgeThreadStatusTypedView() throws {
    var thread = BridgeThread.forTesting(key: "t1")
    thread.status = ThreadStatus.running.rawValue
    try expect(thread.threadStatus == .running, "typed view reads raw status")
    try expect(BridgeThread.forTesting(key: "x").threadStatus == .idle, "default status is idle")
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
```

Register all three in `main()`.

- [ ] **Step 2: Run — expect compile failure**

- [ ] **Step 3: Implement `Sources/BridgeCore/ThreadRegistry.swift`**

```swift
import Foundation

/// Typed view of `BridgeThread.status` — stored raw so on-disk state keeps
/// exact strings, mirroring the ActiveJobStatus pattern.
public enum ThreadStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case idle
    case running
    case waitingForUser
    case failed
}

public struct BridgeThread: Codable, Equatable, Sendable {
    public var key: String
    public var displayName: String
    public var recipient: String
    public var service: String
    public var cwd: String?
    public var codexThreadId: String?
    public var status: String
    public var summary: String?
    public var createdAt: String
    public var lastActivityAt: String
    public var expiresAt: String?
    public var pinned: Bool?
    public var activeJob: ActiveJob?
    public var closedAt: String?

    public init(
        key: String,
        displayName: String,
        recipient: String,
        service: String,
        cwd: String? = nil,
        codexThreadId: String? = nil,
        status: String = ThreadStatus.idle.rawValue,
        summary: String? = nil,
        createdAt: String,
        lastActivityAt: String,
        expiresAt: String? = nil,
        pinned: Bool? = nil,
        activeJob: ActiveJob? = nil,
        closedAt: String? = nil
    ) {
        self.key = key
        self.displayName = displayName
        self.recipient = recipient
        self.service = service
        self.cwd = cwd
        self.codexThreadId = codexThreadId
        self.status = status
        self.summary = summary
        self.createdAt = createdAt
        self.lastActivityAt = lastActivityAt
        self.expiresAt = expiresAt
        self.pinned = pinned
        self.activeJob = activeJob
        self.closedAt = closedAt
    }

    public var threadStatus: ThreadStatus { ThreadStatus(rawValue: status) ?? .idle }

    public func isExpired(now: Date) -> Bool {
        if pinned == true { return false }
        guard let expiresAt, let deadline = DateCodec.parse(expiresAt) else { return false }
        return deadline <= now
    }

    public func isLive(now: Date) -> Bool {
        closedAt == nil && !isExpired(now: now)
    }
}

public struct SentMessageRef: Codable, Equatable, Sendable {
    public var guid: String
    public var threadKey: String
    public var sentAt: String
    public var kind: String   // "reply" | "progress" | "question" | "automation"

    public init(guid: String, threadKey: String, sentAt: String, kind: String) {
        self.guid = guid
        self.threadKey = threadKey
        self.sentAt = sentAt
        self.kind = kind
    }
}

public let maxSentMessageIndexEntries = 200

/// Reserved keys that slug generation must never produce for new threads.
public let reservedThreadKeys: Set<String> = ["desktop"]

public func threadKeySlug(from preview: String, existingKeys: some Collection<String>) -> String {
    let lowered = preview.lowercased()
    let scalars = lowered.unicodeScalars.map { scalar -> Character in
        CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
    }
    let words = String(scalars).split(whereSeparator: \.isWhitespace)
    var slug = ""
    for word in words {
        let candidate = slug.isEmpty ? String(word) : "\(slug)-\(word)"
        if candidate.count > 32 { break }
        slug = candidate
    }
    if slug.isEmpty { slug = "task" }
    let taken = Set(existingKeys)
    if !taken.contains(slug), !reservedThreadKeys.contains(slug) { return slug }
    var counter = 2
    while taken.contains("\(slug)-\(counter)") { counter += 1 }
    return "\(slug)-\(counter)"
}

#if DEBUG
extension BridgeThread {
    public static func forTesting(key: String, recipient: String = "+15206099095", service: String = "iMessage") -> BridgeThread {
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
#endif
```

(If the package does not build test helpers under `#if DEBUG` for `swift run`, drop the `#if DEBUG` guard — check how existing test fixtures access BridgeCore internals first; `forTesting` may also live in the test target as an extension since all members are public.)

- [ ] **Step 4: Run tests — pass; `swift test` compile probe**

- [ ] **Step 5: Commit** — `feat: add BridgeThread/ThreadStatus/SentMessageRef and thread key slugs`

---

### Task 3: BridgeState registry fields, mutations, legacy migration, mirrors

**Files:**
- Modify: `Sources/BridgeCore/Models.swift:638-668` (BridgeState)
- Create: `Sources/BridgeCore/BridgeStateThreadMutations.swift`
- Test: `Sources/BridgeCoreTests/TestsThreadRegistry.swift`

- [ ] **Step 1: Write failing tests**

```swift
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
    // Idempotent:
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
    state.updateThread(key: "blog", now: now) { $0.activeJob = nil; $0.status = ThreadStatus.idle.rawValue }
    try expect(state.activeJob == nil, "mirror clears when no thread is running")
}

func testRunningThreadKeysAndCap() throws {
    var state = defaultBridgeState()
    let now = DateCodec.parse("2026-07-03T12:00:00.000Z")!
    for key in ["a", "b"] {
        var thread = BridgeThread.forTesting(key: key)
        thread.status = ThreadStatus.running.rawValue
        state.upsertThread(thread, now: now)
    }
    try expect(state.runningThreadKeys(now: now) == Set(["a", "b"]), "running keys reported")
    state.enforceThreadCap(maxThreads: 1, now: now)
    try expect(state.liveThreads(now: now).count == 2, "running threads are never evicted by the cap")
}
```

Also add `ActiveJob.forTesting(jobId:threadKey:)` next to `BridgeThread.forTesting` (same file/pattern):

```swift
extension ActiveJob {
    public static func forTesting(jobId: String, threadKey: String? = nil) -> ActiveJob {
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
```

- [ ] **Step 2: Run — expect compile failure**

- [ ] **Step 3: Implement**

Models.swift — add to `BridgeState` (and its init, defaulted nil):

```swift
public var threads: [BridgeThread]?
public var sentMessageIndex: [SentMessageRef]?
```

Add to `ActiveJob` (and init, defaulted nil): `public var threadKey: String?`

New `Sources/BridgeCore/BridgeStateThreadMutations.swift`:

```swift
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

    public mutating func upsertThread(_ thread: BridgeThread, now: Date) {
        var registry = threads ?? []
        if let index = registry.firstIndex(where: { $0.key == thread.key }) {
            registry[index] = thread
        } else {
            registry.append(thread)
        }
        threads = registry
        syncLegacyMirrors()
    }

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
    public mutating func syncLegacyMirrors() {
        let running = (threads ?? [])
            .filter { $0.activeJob != nil && $0.closedAt == nil }
            .sorted { ($0.activeJob?.startedAt ?? "") < ($1.activeJob?.startedAt ?? "") }
        activeJob = running.first?.activeJob
        if let main = thread(forKey: "main") {
            codexSession.sessionId = main.codexThreadId
            codexSession.expiresAt = main.expiresAt
        }
    }
}
```

- [ ] **Step 4: Run tests — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: add thread registry state, mutations, legacy migration and mirrors`

---

### Task 4: Concurrent-save merge for registry and sent-message index

**Files:**
- Modify: `Sources/BridgeCore/Stores.swift:304-332` (mergeBridgeStateForConcurrentSave) and add merge helpers below the existing ones
- Test: `Sources/BridgeCoreTests/TestsThreadRegistry.swift`

- [ ] **Step 1: Write failing tests** (exercise via `JSONFileStore.save` like existing merge tests, or call the pure helpers if you export them; export them as `internal` and test through a `BridgeState`-level round trip the way `TestsAutomationDelivery.swift` does — read that file and mirror its approach)

```swift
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
    var existing = BridgeThread.forTesting(key: "blog")
    existing.lastActivityAt = "2026-07-03T11:00:00.000Z"
    existing.closedAt = "2026-07-03T12:00:00.000Z"          // newer close
    let merged = mergeThreadsForTesting(incoming: [incoming], existing: [existing])
    try expect(merged.first?.closedAt != nil, "a close newer than the other side's activity persists")
}

func testSentMessageIndexMergePrunesAfterUnion() throws {
    let older = (0..<maxSentMessageIndexEntries).map {
        SentMessageRef(guid: "g\($0)", threadKey: "a", sentAt: "2026-07-03T0\($0 % 10):00:00.000Z", kind: "reply")
    }
    let newer = [SentMessageRef(guid: "new", threadKey: "b", sentAt: "2026-07-03T23:00:00.000Z", kind: "reply")]
    let merged = mergeSentMessageIndexForTesting(incoming: newer, existing: older)
    try expect(merged.count == maxSentMessageIndexEntries, "cap enforced after union")
    try expect(merged.contains { $0.guid == "new" }, "newest entry survives")
    let oldestOriginalGuid = older.min { $0.sentAt < $1.sentAt }!.guid
    try expect(!merged.contains { $0.guid == oldestOriginalGuid }, "oldest entry pruned after union")
}
```

For test access, add at the bottom of Stores.swift:

```swift
// Test seams — the merge helpers are private; these mirror the
// updatedLiveSmokeResults-style exposure used elsewhere.
public func mergeThreadsForTesting(incoming: [BridgeThread], existing: [BridgeThread]) -> [BridgeThread] {
    mergeThreads(incoming: incoming, existing: existing)
}
public func mergeSentMessageIndexForTesting(incoming: [SentMessageRef], existing: [SentMessageRef]) -> [SentMessageRef] {
    mergeSentMessageIndex(incoming: incoming, existing: existing)
}
```

(Fix the third assertion when writing it for real: compute the oldest guid from `older` — `"g..."` with the minimum sentAt — and assert it is absent. Keep assertions concrete.)

- [ ] **Step 2: Run — compile failure**

- [ ] **Step 3: Implement in Stores.swift**

Wire into `mergeBridgeStateForConcurrentSave` after the `streamPublishLedger` merge:

```swift
let threads = mergeThreads(incoming: incoming.threads ?? [], existing: existing.threads ?? [])
merged.threads = incoming.threads == nil && existing.threads == nil ? nil : threads
let sentIndex = mergeSentMessageIndex(incoming: incoming.sentMessageIndex ?? [], existing: existing.sentMessageIndex ?? [])
merged.sentMessageIndex = sentIndex.isEmpty ? nil : sentIndex
```

Helpers (below `mergeActiveJob`):

```swift
private func mergeThreads(incoming: [BridgeThread], existing: [BridgeThread]) -> [BridgeThread] {
    var byKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.key, $0) })
    for thread in incoming {
        if let current = byKey[thread.key] {
            byKey[thread.key] = mergeThread(incoming: thread, existing: current)
        } else {
            byKey[thread.key] = thread
        }
    }
    return byKey.values.sorted { lhs, rhs in
        if lhs.createdAt == rhs.createdAt { return lhs.key < rhs.key }
        return lhs.createdAt < rhs.createdAt
    }
}

private func mergeThread(incoming: BridgeThread, existing: BridgeThread) -> BridgeThread {
    let (newer, older) = incoming.lastActivityAt >= existing.lastActivityAt
        ? (incoming, existing)
        : (existing, incoming)
    var merged = newer
    merged.codexThreadId = newer.codexThreadId ?? older.codexThreadId
    merged.cwd = newer.cwd ?? older.cwd
    merged.summary = newer.summary ?? older.summary
    merged.createdAt = min(newer.createdAt, older.createdAt)
    merged.pinned = newer.pinned ?? older.pinned
    // Tombstones win: a close newer than the other side's activity sticks.
    if let closedAt = newer.closedAt ?? older.closedAt {
        let liveSide = newer.closedAt == nil ? newer : older
        if closedAt >= liveSide.lastActivityAt || (newer.closedAt != nil && older.closedAt != nil) {
            merged.closedAt = closedAt
            merged.activeJob = nil
            merged.status = ThreadStatus.idle.rawValue
        } else {
            merged.closedAt = nil
        }
    }
    if merged.closedAt == nil {
        merged.activeJob = mergeActiveJob(incoming: newer.activeJob, existing: older.activeJob)
    }
    return merged
}

private func mergeSentMessageIndex(incoming: [SentMessageRef], existing: [SentMessageRef]) -> [SentMessageRef] {
    var byGuid = Dictionary(uniqueKeysWithValues: existing.map { ($0.guid, $0) })
    for ref in incoming {
        byGuid[ref.guid] = ref
    }
    let merged = byGuid.values.sorted { lhs, rhs in
        if lhs.sentAt == rhs.sentAt { return lhs.guid < rhs.guid }
        return lhs.sentAt < rhs.sentAt
    }
    return Array(merged.suffix(maxSentMessageIndexEntries))
}
```

- [ ] **Step 4: Run tests — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: forward-biased concurrent-save merge for thread registry and sent-message index`

---

### Task 5: MessagesSource reads reply/tapback columns; skip tapback rows for now

**Files:**
- Modify: `Sources/BridgeCore/Models.swift:398-416` (MessageItem), `Sources/BridgeCore/MessagesSource.swift:57-126`
- Modify: `Sources/BridgeCoreTests/BridgeCoreFocusedTests.swift:5149-5184` (fixture schema) and every `INSERT INTO message` fixture that lists columns positionally (grep `INSERT INTO message` in Sources/BridgeCoreTests — they use named columns, so only the schema needs the new columns)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift` (new file)

- [ ] **Step 1: Write failing test**

```swift
func testMessageSourceReadsReplyAndTapbackColumns() async throws {
    // Mirror the setup of testSQLiteMessageSourceAttachmentRowsAndClassification:
    // build paths, makeSmokeMessagesDb(paths:), insert a handle row, then:
    // 1) a plain inbound message,
    // 2) an inline reply (thread_originator_guid = 'bridge-sent-1'),
    // 3) a tapback (associated_message_guid = 'p:0/bridge-sent-1', associated_message_type = 2001, empty text).
    // Fetch with SQLiteMessageSource(dbPath:trustedSenders:) and assert:
    // - all three rows come back (tapback row included despite empty text)
    // - reply row has threadOriginatorGuid == "bridge-sent-1"
    // - tapback row has associatedMessageType == 2001 and
    //   normalizedAssociatedMessageGuid(...) == "bridge-sent-1" (strips the "p:0/" prefix)
}
```

Write it fully by copying the existing test's fixture construction (`BridgeCoreFocusedTests.swift:802` onward) — same `runSQLite` helper, same paths pattern. The three inserts use named columns, e.g.:

```sql
INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, thread_originator_guid)
VALUES (11, 'guid-11', 'continue with the sticky header', 0, 1000000010, 'iMessage', 1, 'bridge-sent-1');
INSERT INTO message (ROWID, guid, text, is_from_me, date, service, handle_id, associated_message_guid, associated_message_type)
VALUES (12, 'guid-12', '', 0, 1000000011, 'iMessage', 1, 'p:0/bridge-sent-1', 2001);
```

- [ ] **Step 2: Run — compile/SQL failure**

- [ ] **Step 3: Implement**

`MessageItem` gains (Codable-compatible optionals, added to init with nil defaults):

```swift
public var threadOriginatorGuid: String?
public var associatedMessageGuid: String?
public var associatedMessageType: Int?
```

Fixture schema (`makeSmokeMessagesDb`): add to `CREATE TABLE message`:

```sql
      thread_originator_guid TEXT,
      associated_message_guid TEXT,
      associated_message_type INTEGER,
```

`fetchNewMessages` SQL — add columns after `a.transfer_name AS transferName`:

```sql
          m.thread_originator_guid AS threadOriginatorGuid,
          m.associated_message_guid AS associatedMessageGuid,
          m.associated_message_type AS associatedMessageType
```

`aggregateRows` — populate the new fields in the `MessageItem` construction:

```swift
threadOriginatorGuid: row.string("threadOriginatorGuid"),
associatedMessageGuid: row.string("associatedMessageGuid"),
associatedMessageType: row.int64("associatedMessageType").map(Int.init),
```

and change the final filter so tapback rows survive:

```swift
return messages.filter { !$0.text.isEmpty || !$0.attachments.isEmpty || $0.associatedMessageType != nil }
```

Add to ThreadRegistry.swift (it is addressing logic):

```swift
/// Messages stores tapback targets as "p:<part>/<guid>"; strip the part prefix.
public func normalizedAssociatedMessageGuid(_ raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    if let slash = raw.firstIndex(of: "/"), raw.hasPrefix("p:") {
        return String(raw[raw.index(after: slash)...])
    }
    return raw
}
```

**Production-schema caveat for the live gate:** the real `chat.db` has had these three columns since macOS 11, so no runtime fallback is needed; if `sqlite3` errors on a column, Doctor output will show the query failure — verify on the live DB during the gate pass (`sqlite3 -readonly ~/Library/Messages/chat.db "SELECT thread_originator_guid FROM message LIMIT 1"`).

In `BridgeService.processIncoming` (BridgeService.swift:200), skip tapbacks before any other routing (they gain meaning in Phase 2):

```swift
if message.associatedMessageType != nil {
    logBridgeServiceWarning("Ignoring tapback/associated message \(message.guid) (Phase 2 will route these).")
    return
}
```

- [ ] **Step 4: Run tests (including the existing SQLite source tests) — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: read inline-reply and tapback columns from chat.db; skip tapbacks pending Phase 2`

---

### Task 6: Capture sent-message GUIDs in delivery evidence

**Files:**
- Modify: `Sources/BridgeCore/Models.swift:471-487` (OutboundDeliveryEvidence), `Sources/BridgeCore/ReplySink.swift` (both evidence SQL builders + parsers)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing test** — extend the existing delivery-evidence test pattern (grep `messagesTextDeliveryEvidence` in Sources/BridgeCoreTests for the fixture; mirror it): insert an outgoing row with `guid = 'bridge-sent-1'`, call `messagesTextDeliveryEvidence`, assert `evidence.dbGuid == "bridge-sent-1"`.

- [ ] **Step 2: Run — failure**

- [ ] **Step 3: Implement**

`OutboundDeliveryEvidence` gains `public var dbGuid: String?` (init default nil).

In ReplySink.swift `outgoingTextEvidenceSQL` change the SELECT list to include guid (current query selects `ROWID, error, date_delivered` piped as 3 fields — read the exact SELECT at the top of the file and append `, m.guid`), then in `messagesTextDeliveryEvidence` change `fields.count == 3` to `== 4`, parse `let guid = fields[3]`, and pass `dbGuid: guid.isEmpty ? nil : guid` into the two `OutboundDeliveryEvidence(...)` constructions. Apply the same change to the attachment-evidence SQL/parser (`ReplySink.swift:~230-260`, the second `dateDelivered:` construction at line 242).

- [ ] **Step 4: Run — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: capture outgoing message guid in delivery evidence`

---### Task 7: Record SentMessageRefs when sending on behalf of a thread

**Files:**
- Modify: `Sources/BridgeCore/BridgeService.swift:1396-1495` (send recording path)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing test** — use the existing fake ReplySink pattern (grep `makeReplySink` usage in tests; the fakes return canned `OutboundDeliveryEvidence`). Have the fake return evidence with `dbGuid: "bridge-sent-1"`, call `service.sendReplyRecording(..., threadKey: "blog", kind: "reply")`, then assert `state.threadKey(forSentGuid: "bridge-sent-1") == "blog"`.

- [ ] **Step 2: Run — compile failure**

- [ ] **Step 3: Implement**

Change signatures (default parameters keep existing call sites compiling):

```swift
func sendReplyRecording(_ replySink: ReplySink, recipient: String, service: String, text: String, threadKey: String? = nil, kind: String = "reply") async throws
func sendAttachmentRecording(_ replySink: ReplySink, recipient: String, service: String, filePath: String, threadKey: String? = nil) async throws
func sendOutgoingReply(_ text: String, replySink: ReplySink, recipient: String, service: String, config: BridgeConfig, request: PromptRequest, threadKey: String? = nil) async throws
```

`sendOutgoingReply` forwards its `threadKey` to both inner sends (including the direct `replySink.sendReply` branch at line 1408 — convert that call to `sendReplyRecording(..., threadKey: threadKey)` so it records evidence too; that is an existing inconsistency worth folding in).

In `sendReplyRecording`/`sendAttachmentRecording`, after `recordOutboundSendCompleted(...)`:

```swift
if let threadKey, let guid = evidence.dbGuid {
    try? mutateStateAndSave { state in
        state.appendSentMessageRef(SentMessageRef(guid: guid, threadKey: threadKey, sentAt: DateCodec.iso(now()), kind: kind))
    }
}
```

(`sendAttachmentRecording` uses `kind: "reply"` — attachments are part of a reply.)

- [ ] **Step 4: Run — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: index bridge-sent message guids by thread`

---

### Task 8: Per-destination pending batches

**Files:**
- Modify: `Sources/BridgeCore/Models.swift:418-432` (PendingBatch), `Sources/BridgeCore/BridgeStateQueueMutations.swift`
- Modify: `Sources/BridgeCore/BridgeService.swift:239-266` (append/finalize/sync)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing tests**

```swift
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
```

Add `MessageItem.forTesting(rowId:guid:text:)` beside the other test factories (handleId "+15206099095", service "iMessage", receivedAt "2026-07-03T12:00:00.000Z", attachments []).

- [ ] **Step 2: Run — compile failure**

- [ ] **Step 3: Implement**

`PendingBatch` gains `public var threadKey: String?` (init default nil; nil = "unrouted → becomes a new thread on start").

`BridgeState` gains `public var pendingBatches: [PendingBatch]?` — the legacy singular `pendingBatch` field stays for decode compatibility; add a migration line to `migrateLegacySessionToThreadRegistryIfNeeded`:

```swift
if let legacy = pendingBatch {
    pendingBatches = (pendingBatches ?? []) + [legacy]
    pendingBatch = nil
}
```

Rewrite the two batching mutations in BridgeStateQueueMutations.swift (replacing 4–41):

```swift
mutating func appendPendingBatchMessage(
    _ message: MessageItem,
    threadKey: String?,
    batchWindowMs: Int,
    messageDate: Date
) -> PendingBatch? {
    let deadline = DateCodec.iso(messageDate.addingTimeInterval(Double(batchWindowMs) / 1000))
    var batches = pendingBatches ?? []
    guard let index = batches.firstIndex(where: { $0.threadKey == threadKey && $0.handleId == message.handleId && $0.service == message.service }) else {
        var batch = PendingBatch(
            handleId: message.handleId,
            service: message.service,
            startedAt: DateCodec.iso(messageDate),
            deadlineAt: deadline,
            items: [message]
        )
        batch.threadKey = threadKey
        batches.append(batch)
        pendingBatches = batches
        return nil
    }
    if let currentDeadline = DateCodec.parse(batches[index].deadlineAt), messageDate > currentDeadline {
        let finalized = batches.remove(at: index)
        var batch = PendingBatch(
            handleId: message.handleId,
            service: message.service,
            startedAt: DateCodec.iso(messageDate),
            deadlineAt: deadline,
            items: [message]
        )
        batch.threadKey = threadKey
        batches.append(batch)
        pendingBatches = batches
        return finalized
    }
    batches[index].items.append(message)
    batches[index].deadlineAt = deadline
    pendingBatches = batches
    return nil
}

mutating func finalizeExpiredPendingBatches(now: Date) -> [PendingBatch] {
    var batches = pendingBatches ?? []
    var finalized: [PendingBatch] = []
    batches.removeAll { batch in
        guard let deadline = DateCodec.parse(batch.deadlineAt) else {
            finalized.append(batch)
            return true
        }
        if deadline <= now { finalized.append(batch); return true }
        return false
    }
    pendingBatches = batches.isEmpty ? nil : batches
    return finalized
}

mutating func finalizeAllPendingBatches() -> [PendingBatch] {
    let batches = pendingBatches ?? []
    pendingBatches = nil
    return batches
}
```

Keep the legacy `appendPendingBatchMessage(_:batchWindowMs:messageDate:)` as a thin wrapper calling the new one with `threadKey: nil` **only if** other call sites still need it — grep first; if only BridgeService calls it, delete the old signature and update the caller (next step). Delete `finalizePendingBatchForQueue` and fix its callers.

BridgeService changes:

- `appendToPendingBatch(config:message:)` gains a `threadKey: String?` parameter and forwards it.
- `finalizePendingBatch()` becomes:

```swift
@discardableResult
private func finalizePendingBatch() -> [PendingBatch] {
    let batches = stateBox.mutate { state in
        state.finalizeAllPendingBatches()
    }
    for batch in batches { jobQueue.enqueuePromptBatch(batch) }
    return batches
}
```

- `syncPendingBatch(config:)` becomes:

```swift
private func syncPendingBatch(config: BridgeConfig) async throws {
    let expired = stateBox.mutate { state in
        state.finalizeExpiredPendingBatches(now: now())
    }
    for batch in expired { jobQueue.enqueuePromptBatch(batch) }
}
```

- `hasPendingTickWork` (BridgeService.swift:176): `state.pendingBatch != nil` → `state.pendingBatches?.isEmpty == false`; `state.activeJob != nil` → `!state.runningThreadKeys(now: now()).isEmpty` (also add pending queue check `!jobQueue.isEmpty`).
- `takeLastRecoverablePromptBatch` (BridgeStateQueueMutations.swift:43-52): change `pendingBatch = nil` to `pendingBatches = nil`.

- [ ] **Step 4: Run all suites — pass (several existing tests exercise batching; update any that reference `state.pendingBatch` to `pendingBatches`); compile probe**

- [ ] **Step 5: Commit** — `feat: per-destination pending batches keyed by routed thread`

---

### Task 9: Routing, concurrent job execution, tagging, per-thread sessions

This is the load-bearing task.

**Persistence rule (from Task 4 review):** any code path that mutates a
thread's registry entry MUST persist via `stores.state.update { }` /
`mutateStateAndSave` (transform under the file lock against fresh disk state),
never via `save(staleSnapshot)`. The concurrent-save merge resolves job
presence by newest `lastActivityAt`, so saving a stale snapshot that stamped a
thread's activity can drop another writer's just-started job record. The merge
is the cross-process safety net (codexmsgctl writes the same file), not a
license for stale in-process writes.

**Additional Task 9 requirements (from Task 8 review):**
- Scope `takeLastRecoverablePromptBatch`'s pending-batch clearing to the batch
  matching the recoverable batch's destination (threadKey/handleId/service),
  with a test. Today it clears every destination's pending batch — parity with
  the old single-batch world, but a data-loss cliff once routing creates
  concurrent destination batches (dropped messages are not re-fetched because
  the row cursor has already advanced).
- Convert the codexmsgctl save sites that hold a loaded state snapshot across
  awaits (Sources/codexmsgctl-swift/main.swift ~468, ~542) to
  `stores.state.update { }` transforms. `pendingBatches` (like the legacy
  `pendingBatch`) is deliberately NOT union-merged on concurrent save — batch
  removal is the finalize signal, and a union would resurrect already-enqueued
  batches and double-run prompts — so stale wholesale saves from the CLI are
  the one real clobber risk.
- Tidy `syncPendingBatch(config:)` (config param now unused; no awaiting work).

**Files:**
- Modify: `Sources/BridgeCore/BridgeJobQueue.swift`
- Modify: `Sources/BridgeCore/BridgeService.swift` — `processIncoming` (200-222), `drainQueue` (268-289), `startPromptBatch` (1155-1217), `sessionIsExpired` (1314-1318), `runActiveCodexJob` (1320-1365), `invokeCodexWithRecovery`/`invokeCodex` (1367-1394), `updateActiveJob`/`clearActiveJob`/`updateCodexSession`/`resetCodexSession` (grep for definitions), `activeCodexTask` property
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing tests** (use the fake source/sink/codex factories from `TestsBridgeServiceLifecycle.swift` — read that file first and copy its service-construction pattern exactly)

```swift
func testInlineReplyRoutesToAnchoredThread() async throws {
    // Seed state: thread "blog" (idle) + sentMessageIndex entry guid "bridge-sent-1" -> "blog".
    // Inbound message with threadOriginatorGuid = "bridge-sent-1".
    // Tick until job runs. Assert the fake codex backend was invoked with the
    // "blog" thread's codexThreadId as sessionId, and state.thread(forKey: "blog")
    // has the new activity timestamp.
}

func testUnroutedPromptCreatesNewThread() async throws {
    // Inbound plain message, no anchor. Tick. Assert a new thread exists whose
    // displayName derives from the batch preview, is not "main", and the reply
    // text sent through the fake sink is prefixed with 【<displayName>】.
}

func testConcurrentThreadsRespectCap() async throws {
    // maxConcurrentThreads = 1. Two threads with queued batches. Tick.
    // Assert only one job started; second batch stays queued; after first
    // completes (fake codex resolves), a later tick starts the second.
}

func testSingleLiveThreadOmitsTag() async throws {
    // Only the migrated "main" thread exists. Assert replies carry no 【main】 prefix
    // (post-deploy behavior identical to today until multi-thread is used).
}
```

- [ ] **Step 2: Run — failures**

- [ ] **Step 3: Implement, in this order:**

**(a) BridgeJobQueue** — replace `dequeueNext(hasActiveJob:)`:

```swift
public func dequeueNext(isBlocked: (BridgeJob) -> Bool) -> BridgeJob? {
    lock.lock()
    defer { lock.unlock() }
    guard let index = jobs.firstIndex(where: { !isBlocked($0) }) else { return nil }
    return jobs.remove(at: index)
}
```

**(b) drainQueue** — compute gating from the registry each iteration:

```swift
@discardableResult
private func drainQueue() async throws -> Bool {
    var ranQueuedJob = false
    while true {
        let nowDate = now()
        let running = state.runningThreadKeys(now: nowDate)
        let cap = (try? stores.config.load())?.codex.effectiveMaxConcurrentThreads ?? 3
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
```

**(c) processIncoming** — route before batching (replaces lines 200-222; the tapback skip from Task 5 stays first):

```swift
private func processIncoming(config: BridgeConfig, message: MessageItem) {
    if message.associatedMessageType != nil {
        logBridgeServiceWarning("Ignoring tapback/associated message \(message.guid) (Phase 2 will route these).")
        return
    }
    if shouldRouteToPendingInteractiveCallback(message) {
        jobQueue.enqueueInteractiveCallbackReply(message)
        return
    }
    if state.runningThreadKeys(now: now()).isEmpty, replayLastRecoverableBatchIfRequested(message) {
        return
    }
    if let command = localCommandName(message.text), message.attachments.isEmpty {
        finalizePendingBatch()
        jobQueue.enqueueLocalCommand(command, message)
        return
    }
    let anchorKey = resolveAnchoredThreadKey(message)
    appendToPendingBatch(config: config, message: message, threadKey: anchorKey)
}

/// Phase 1 routing: inline-reply anchor or nothing.
private func resolveAnchoredThreadKey(_ message: MessageItem) -> String? {
    guard let originator = message.threadOriginatorGuid,
          let key = state.threadKey(forSentGuid: originator),
          let thread = state.thread(forKey: key),
          thread.closedAt == nil else { return nil }
    return key
}
```

(Note the behavior change: local commands now always cut the pending batch and enqueue, matching today's no-active-job branch; the old "commands enqueue without finalizing while a job runs" distinction is obsolete because batching is per-destination.)

**(d) startPromptBatch** — resolve/create the thread, then start its job (replaces 1155-1217; the automation-draft path stays untouched upstream of this):

```swift
func startPromptBatch(_ batch: PendingBatch) async throws {
    let config = try stores.config.load()
    let replySink = makeReplySink(config)
    try await recoverPreviousImageReferenceIfNeeded(for: batch)
    if shouldAskForMissingSourceImage(batch) {
        try await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service,
            text: "Please send the image you want me to modify, then tell me the edit you want.")
        return
    }
    let jobStartedAt = now()
    let jobId = UUID().uuidString
    let threadKey = try mutateStateAndSave { state -> String in
        resolveOrCreateThread(for: batch, state: &state, config: config, now: jobStartedAt)
    }
    var activeJob = ActiveJob(
        jobId: jobId,
        guid: batch.items.last?.guid,
        rowId: batch.items.last?.rowId,
        type: "promptBatch",
        receivedAt: DateCodec.iso(jobStartedAt),
        promptPreview: buildBatchPreview(batch),
        recipient: batch.handleId,
        service: batch.service,
        startedAt: DateCodec.iso(jobStartedAt),
        lastProgressAt: nil, lastUserUpdateAt: nil, lastEventAt: nil,
        codexPid: nil, codexSessionId: nil, codexTurnId: nil,
        outputPath: nil, sessionLogPath: nil,
        status: ActiveJobStatus.starting.rawValue,
        lastObservedSummary: "Starting.",
        permissionRecoveryAttempts: 0,
        waitingForPermissionSince: nil, lastPermissionEventId: nil,
        recoverableBatch: batch
    )
    activeJob.threadKey = threadKey
    let request = try mutateStateAndSave { state -> PromptRequest in
        let request = buildPromptRequest(from: batch, recentMediaRefs: state.recentMediaRefs ?? [])
        _ = state.updateThread(key: threadKey, now: jobStartedAt) { thread in
            thread.activeJob = activeJob
            thread.status = ThreadStatus.running.rawValue
        }
        return request
    }
    let longTask = usesLongTaskTimeout(request.promptText)
    let effectiveConfig = configForPrompt(config, request: request)
    if longTask, effectiveConfig.effectiveActiveJobAckEnabled {
        try? await sendReplyRecording(replySink, recipient: batch.handleId, service: batch.service,
            text: taggedText(effectiveConfig.effectiveActiveJobAckText, threadKey: threadKey),
            threadKey: threadKey, kind: "progress")
        updateActiveJob(jobId: jobId) { job in
            job.lastUserUpdateAt = DateCodec.iso(now())
        }
    }
    let task = Task { [weak self] in
        await self?.runActiveCodexJob(jobId: jobId, threadKey: threadKey, config: effectiveConfig, request: request, batch: batch)
    }
    registerActiveCodexTask(jobId: jobId, task: task)
}

private func resolveOrCreateThread(for batch: PendingBatch, state: inout BridgeState, config: BridgeConfig, now nowDate: Date) -> String {
    if let key = batch.threadKey, let existing = state.thread(forKey: key), existing.closedAt == nil {
        return key
    }
    let existingKeys = (state.threads ?? []).map(\.key)
    let key = threadKeySlug(from: buildBatchPreview(batch), existingKeys: existingKeys)
    let ttlMs = config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs)
    let thread = BridgeThread(
        key: key,
        displayName: key,
        recipient: batch.handleId,
        service: batch.service,
        cwd: config.codex.cwd,
        createdAt: DateCodec.iso(nowDate),
        lastActivityAt: DateCodec.iso(nowDate),
        expiresAt: DateCodec.iso(nowDate.addingTimeInterval(Double(ttlMs) / 1000))
    )
    state.upsertThread(thread, now: nowDate)
    state.enforceThreadCap(maxThreads: config.codex.effectiveMaxThreads, now: nowDate)
    return key
}
```

`activeCodexTask: Task<Void, Never>?` becomes a dictionary with the same locking style the property currently uses:

```swift
private var activeCodexTasks: [String: Task<Void, Never>] = [:]
private func registerActiveCodexTask(jobId: String, task: Task<Void, Never>) { activeCodexTasks[jobId] = task }
private func unregisterActiveCodexTask(jobId: String) { activeCodexTasks[jobId] = nil }
```

(Grep every use of `activeCodexTask` — `/cancel` handling and `stop()` — and convert: cancel-all on stop; `/cancel` is Task 10.)

**(e) Tagging helper** (BridgeService):

```swift
private func taggedText(_ text: String, threadKey: String) -> String {
    let live = state.liveThreads(now: now())
    guard live.count > 1, let thread = state.thread(forKey: threadKey) else { return text }
    return "【\(thread.displayName)】 \(text)"
}
```

**(f) runActiveCodexJob** — signature gains `threadKey: String`; every `sendReplyRecording`/`sendOutgoingReply` call inside passes `threadKey:` and wraps text in `taggedText(_:threadKey:)`; `updateCodexSession { ... }` blocks are replaced by per-thread updates:

```swift
// success path, replacing updateCodexSession at 1330-1333:
_ = try? mutateStateAndSave { state in
    state.updateThread(key: threadKey, now: now()) { thread in
        thread.status = ThreadStatus.idle.rawValue
    }
}
// failure paths set thread.status = ThreadStatus.failed.rawValue instead.
```

`clearActiveJob(jobId:)` (grep its definition) must clear `thread.activeJob` for the thread whose job matches `jobId` (find via `state.threads` scan), call `unregisterActiveCodexTask(jobId:)`, and rely on `syncLegacyMirrors()` (called inside `updateThread`) for the legacy field. Same for `updateActiveJob(jobId:)` — it now finds the job inside the owning thread and rewrites it there (the mirror keeps `state.activeJob` in sync automatically).

**(g) Sessions per thread** — `invokeCodexWithRecovery`/`invokeCodex` gain `threadKey: String`:

```swift
private func invokeCodexWithRecovery(config: BridgeConfig, request: PromptRequest, jobId: String, threadKey: String, replySink: ReplySink, recipient: String, service: String) async throws -> String {
    let nowDate = now()
    let thread = state.thread(forKey: threadKey)
    let expired = thread.map { $0.isExpired(now: nowDate) || $0.codexThreadId == nil } ?? true
    let sessionId = expired ? nil : thread?.codexThreadId
    return try await invokeCodex(config: config, request: request, sessionId: sessionId, jobId: jobId, threadKey: threadKey, replySink: replySink, recipient: recipient, service: service)
}
```

and `invokeCodex`'s post-invoke session update becomes:

```swift
let ttlMs = config.codex.effectiveThreadTtlMs(sessionTtlMs: config.sessionTtlMs)
_ = try? mutateStateAndSave { state in
    state.updateThread(key: threadKey, now: now()) { thread in
        thread.codexThreadId = result.sessionId ?? thread.codexThreadId
        thread.expiresAt = DateCodec.iso(now().addingTimeInterval(Double(ttlMs) / 1000))
    }
}
```

Per-thread `cwd`: in the same change, `invokeCodex` must pass the thread's cwd override to the backend. Grep how `config.codex.cwd` reaches `CodexAppServerSupport` — `makeDefaultCodex(config, ...)` receives `config`; construct the backend with a config whose `codex.cwd` is `state.thread(forKey: threadKey)?.cwd ?? config.codex.cwd`:

```swift
var backendConfig = config
if let threadCwd = state.thread(forKey: threadKey)?.cwd { backendConfig.codex.cwd = threadCwd }
```

**(h) `sessionIsExpired`/`resetCodexSession`/`updateCodexSession`** — grep all callers. `sessionIsExpired` is superseded by the per-thread check in (g); delete it and fix callers (`invokeCodexWithRecovery` was the main one; `/new`-`/reset` handling moves in Task 10). Keep `updateCodexSession` only if smoke paths still use it; otherwise delete.

**(i) `handleCodexStreamEvent`** (1598-1677) — signature gains `threadKey: String`; progress/question/blocker sends pass `threadKey:` + `taggedText`; per-job throttling state stays keyed by jobId (already is).

- [ ] **Step 4: Run all suites — this will surface every missed call site; fix until green; compile probe**

- [ ] **Step 5: Commit** — `feat: concurrent per-thread codex jobs with routing, tagging, per-thread sessions`

---

### Task 10: Lifecycle commands and expiry (`/cancel`, `/reset`, tick expiry, recovery)

**Files:**
- Modify: `Sources/BridgeCore/BridgeService.swift` — `runLocalCommand` (1078-1153), `expireAndRecover` (118-122), `recoverDetachedActiveJobIfNeeded` (grep), `stop()` (101-104)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing tests**

```swift
func testTickExpiresIdleThreads() async throws {
    // Seed an idle thread with expiresAt in the past; tick; assert closedAt set.
}

func testCancelWithSingleRunningThreadCancels() async throws {
    // One running thread; "/cancel" message; assert job cleared, thread idle,
    // reply mentions the thread's display name.
}

func testCancelAmbiguousListsThreads() async throws {
    // Two running threads; "/cancel" unanchored; assert no job cancelled and the
    // reply lists both display names.
}

func testAnchoredResetClosesOnlyThatThread() async throws {
    // Two idle threads; "/reset" sent as inline reply anchored to thread A's sent guid;
    // assert A closed, B untouched.
}
```

- [ ] **Step 2: Run — failures**

- [ ] **Step 3: Implement**

`expireAndRecover` adds as its first statement:

```swift
try mutateStateAndSave { state in
    state.expireIdleThreads(now: now())
}
```

`runLocalCommand` currently receives only the command string; anchored commands need the message. Change `handleLocalCommand` (468-486) to pass the anchor: resolve `resolveAnchoredThreadKey(message)` there and hand it to the command implementations that accept one (`/cancel`, `/reset`, `/new`, `/codex open`). Inside `runLocalCommand`, the `/cancel` branch becomes:

```swift
case "cancel":
    let running = state.liveThreads(now: now()).filter { $0.activeJob != nil }
    let target: BridgeThread?
    if let anchorKey, let anchored = running.first(where: { $0.key == anchorKey }) {
        target = anchored
    } else if running.count == 1 {
        target = running[0]
    } else if running.isEmpty {
        return "No Codex job is running."
    } else {
        return "Multiple threads are running: " + running.map { "【\($0.displayName)】" }.joined(separator: ", ") + ". Reply to one of that thread's messages with /cancel to pick it."
    }
    // reuse the existing cancellation body (kill pid, cancel task, clear job),
    // parameterized by target's jobId/threadKey instead of state.activeJob
```

(The existing cancel body reads `state.activeJob` — lift it into a helper `cancelJob(jobId:threadKey:)` and call it from both the legacy path and here. Keep pid-kill and callback-cancel behavior identical.)

`/reset` and `/new`: anchored → `closeThread(key: anchorKey)` with confirmation text naming the thread; unanchored with zero-or-one live threads → close `main` (or the sole thread), matching legacy semantics; unanchored with several → list them like `/cancel` does. Preserve the existing guard that refuses reset while that thread's job runs.

`recoverDetachedActiveJobIfNeeded` — read its implementation; it recovers `state.activeJob` after a crash. Generalize: iterate `state.threads` and recover each thread whose `activeJob != nil` but has no registered task (`activeCodexTasks[jobId] == nil`), using the same recoverableBatch replay logic per thread.

`stop()` — cancel all `activeCodexTasks.values`.

- [ ] **Step 4: Run — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: per-thread cancel/reset, idle-thread expiry, multi-job crash recovery`

---

### Task 11: `/threads` command and `/status` extension

**Files:**
- Modify: `Sources/BridgeCore/BridgeService.swift` — `runLocalCommand` dispatch + new text builder; `/help` text; `statusText` (grep the `/status` implementation)
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Write failing test**

```swift
func testThreadsCommandListsRegistry() async throws {
    // Seed threads "blog" (running, summary "sticky header") and "desktop" (idle, pinned).
    // runLocalCommand("threads") output must contain both display names, their
    // status words, and the cwd basename for non-default cwds.
}
```

- [ ] **Step 2: Run — failure**

- [ ] **Step 3: Implement**

```swift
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
```

Wire `case "threads": return threadsCommandText()` into `runLocalCommand`, add a `/threads` line to the `/help` text, and extend the `/status` builder: where it prints the single active-job line today, print one line per running thread (reuse the existing job-line formatting, prefixed by `【name】`).

- [ ] **Step 4: Run — pass; compile probe**

- [ ] **Step 5: Commit** — `feat: /threads command and multi-thread /status`

---

### Task 12: Smoke variants, docs, version

**Files:**
- Modify: `Sources/BridgeCore/BridgeService+Smoke.swift` (dispatch at `runCodexSmokeCommand`), `Sources/BridgeCore/BridgeGateChecklist.swift` (if it enumerates smoke names — grep)
- Modify: `docs/BRIDGE_GATE_GOALS.md`, `docs/KNOWN_LIMITATIONS.md`, `VERSION`, `CHANGELOG.md`, `Sources/BridgeCore/BridgeVersion.swift`
- Test: `Sources/BridgeCoreTests/TestsAggregatorService.swift`

- [ ] **Step 1: Read `BridgeService+Smoke.swift` case "text" and case "app-server" end-to-end first.** New variants follow the same marker-based shape:
  - `/codex smoke multithread` — seeds two synthetic prompt batches with distinct new-thread destinations through the real pipeline (fake-free: real registry, real queue, fake codex only if the existing smokes fake it — match whatever "app-server" does), waits for both to complete, and replies with a summary asserting two distinct thread keys ran and both replies were tagged.
  - `/codex smoke reply-anchor` — sends a probe text recording its evidence guid, then simulates (or instructs the operator to send) an inline reply to it, and verifies the router resolves the anchor to the probe's thread; reply with `SMOKE reply-anchor OK <threadKey>` or the failure detail. Model the operator-interaction shape on `case "callback"` which already waits for a live reply.

- [ ] **Step 2: Write a deterministic test for each smoke** (mirroring `testCodexSmokeAppServerCommandRunsFinalAnswerProbe` in structure) plus register them.

- [ ] **Step 3: Implement the two smoke cases; update `/codex smoke` help listing and gate checklist references.**

- [ ] **Step 4: Docs and version.**
  - `docs/BRIDGE_GATE_GOALS.md`: add Phase 1 gate rows (deterministic suites; `smoke multithread`; `smoke reply-anchor` from the trusted number; Doctor/status agreement on thread counts).
  - `docs/KNOWN_LIMITATIONS.md`: replace the single-session/single-cwd items with the new reality (per-thread cwd defaults to global; dispatcher/NL routing arrives in Phase 3; tapbacks ignored until Phase 2).
  - Bump `VERSION` to `0.4.0`, add a CHANGELOG entry titled `0.4.0`, update `BridgeVersion.current`, and run `BuildSupport/check-version-consistency.zsh` — must pass.

- [ ] **Step 5: Full verification** — `swift test` (compile probe), `swift run BridgeCoreTests`, `swift run BridgeCoreSelfTest`. All green.

- [ ] **Step 6: Commit** — `feat: multithread and reply-anchor smokes, gate docs, v0.4.0`

---

## Post-implementation gates (before merge to main)

Per house discipline, the branch merges only after:
1. Deterministic suites green (`swift run BridgeCoreTests`, `swift run BridgeCoreSelfTest`, `swift test` compile probe).
2. `./BuildSupport/install-local-app.zsh --safety preserve` deploys the branch build.
3. Live trusted-Messages evidence from the user's number: `/threads`, two concurrent tagged threads, an inline-reply continuation, `/codex smoke multithread`, `/codex smoke reply-anchor`.
4. Doctor/status agree with state.json (thread counts, no stale legacy mirror drift). Remember: Doctor TCC checks FAIL spuriously from an unprivileged shell — judge helper health by state.json mtime cadence and helper PID stability.
