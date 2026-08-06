@testable import BridgeCore
import Foundation
import Testing

@Suite("Task 5 incremental automation state", .serialized)
struct Task5IncrementalTests {
    @Test("missing scan mode is legacy and invalid explicit mode fails validation")
    func modeCompatibility() throws {
        let paths = makeTestRuntimePaths()
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        #expect(config.effectiveAutomationScanMode == .legacy)

        config.automationScanMode = "shadow"
        #expect(config.effectiveAutomationScanMode == .shadow)
        try validateConfig(config)

        config.automationScanMode = "fast"
        #expect(throws: StoreError.self) {
            try validateConfig(config)
        }
    }

    @Test("cursor state decodes legacy files and safely ignores future cursor fields")
    func cursorStateCompatibility() throws {
        let legacy = Data(#"{"lastProcessedRowId":7,"codexSession":{}}"#.utf8)
        let old = try JSONDecoder().decode(BridgeState.self, from: legacy)
        #expect(old.automationScanCursors == nil)

        let future = Data(#"{"lastProcessedRowId":7,"codexSession":{},"automationScanCursors":{"daily":{"rolloutIdentity":"1:2","committedByteOffset":81,"lastCompleteTurnId":"turn-1","discoveredAt":"2026-08-01T00:00:00.000Z","updatedAt":"2026-08-02T00:00:00.000Z","futureEvidence":"ignored"}}}"#.utf8)
        let decoded = try JSONDecoder().decode(BridgeState.self, from: future)
        #expect(decoded.automationScanCursors?["daily"]?.committedByteOffset == 81)
        #expect(decoded.automationScanCursors?["daily"]?.lastCompleteTurnId == "turn-1")
        let roundTrip = try JSONDecoder().decode(BridgeState.self, from: JSONEncoder.pretty.encode(decoded))
        #expect(roundTrip.automationScanCursors == decoded.automationScanCursors)
    }

    @Test("concurrent cursor merge does not regress an offset or split evidence")
    func cursorMergeIsMonotonicAndPaired() throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let first = AutomationScanCursor(
            rolloutIdentity: "1:2",
            committedByteOffset: 200,
            lastCompleteTurnId: "turn-2",
            discoveredAt: "2026-08-01T00:00:00.000Z",
            updatedAt: "2026-08-02T00:00:00.000Z"
        )
        let stale = AutomationScanCursor(
            rolloutIdentity: "1:2",
            committedByteOffset: 100,
            lastCompleteTurnId: "turn-1",
            discoveredAt: "2026-08-01T00:00:00.000Z",
            updatedAt: "2026-08-03T00:00:00.000Z"
        )
        var disk = defaultBridgeState()
        disk.automationScanCursors = ["daily": first]
        let store = RuntimeStores(paths: paths).state
        try store.save(disk)
        var incoming = defaultBridgeState()
        incoming.automationScanCursors = ["daily": stale]
        try store.save(incoming)

        let merged = try store.load().automationScanCursors?["daily"]
        #expect(merged?.committedByteOffset == 200)
        #expect(merged?.lastCompleteTurnId == "turn-2")

        var invalidated = first
        invalidated.updatedAt = "2026-08-04T00:00:00.000Z"
        invalidated.invalidatedAt = "2026-08-04T00:00:00.000Z"
        invalidated.invalidationReason = "truncation"
        var invalidationState = defaultBridgeState()
        invalidationState.automationScanCursors = ["daily": invalidated]
        try store.save(invalidationState)
        var restarted = stale
        restarted.committedByteOffset = 3
        restarted.updatedAt = "2026-08-05T00:00:00.000Z"
        restarted.invalidatedAt = nil
        restarted.invalidationReason = nil
        var restartedState = defaultBridgeState()
        restartedState.automationScanCursors = ["daily": restarted]
        try store.save(restartedState)
        #expect(try store.load().automationScanCursors?["daily"]?.committedByteOffset == 3)
    }

    @Test("incremental reader commits complete lines and reads zero unchanged bytes")
    func incrementalReaderZeroIdleBytesAndPartialLine() throws {
        let fileSystem = Task5MemoryRolloutFileSystem()
        let file = URL(fileURLWithPath: "/sessions/rollout-a.jsonl")
        let first = """
        {"type":"session_meta","payload":{"id":"session-a"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}
        {"timestamp":"2026-08-05T10:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"ready"}}

        """
        fileSystem.set(file, identity: "7:9", contents: Data(first.utf8), modifiedAt: 1)
        let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)
        let initial = reader.read(file: file, routeIds: ["daily"], cursor: nil, now: Date(timeIntervalSince1970: 10))
        #expect(initial.classification == .valid)
        #expect(initial.runs.map(\.sessionId) == ["session-a#turn-1"])
        #expect(initial.cursor?.committedByteOffset == UInt64(first.utf8.count))

        fileSystem.resetReadCount()
        var cursor = try #require(initial.cursor)
        for _ in 0..<100 {
            let idle = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date(timeIntervalSince1970: 11))
            #expect(idle.bytesRead == 0)
            cursor = try #require(idle.cursor)
        }
        #expect(fileSystem.bytesRead == 0)

        let partial = #"{"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}"#
        fileSystem.append(file, Data(partial.utf8), modifiedAt: 2)
        let partialResult = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date(timeIntervalSince1970: 12))
        #expect(partialResult.classification == .valid)
        #expect(partialResult.cursor?.committedByteOffset == cursor.committedByteOffset)
        let readsAfterPartial = fileSystem.bytesRead
        guard let partialCursor = partialResult.cursor else {
            Issue.record("partial read must retain a cursor")
            return
        }
        let unchangedPartial = reader.read(file: file, routeIds: ["daily"], cursor: partialCursor, now: Date(timeIntervalSince1970: 13))
        #expect(unchangedPartial.bytesRead == 0)
        #expect(fileSystem.bytesRead == readsAfterPartial)
    }

    @Test("incremental reader invalidates replacement truncation corruption and missing files")
    func incrementalReaderInvalidations() throws {
        let fileSystem = Task5MemoryRolloutFileSystem()
        let file = URL(fileURLWithPath: "/sessions/rollout-a.jsonl")
        fileSystem.set(file, identity: "1:1", contents: Data("{}\n".utf8), modifiedAt: 1)
        let cursor = AutomationScanCursor(
            rolloutIdentity: "1:1", committedByteOffset: 3, lastCompleteTurnId: nil,
            discoveredAt: "2026-08-05T00:00:00.000Z", updatedAt: "2026-08-05T00:00:00.000Z",
            observedFileSize: 3
        )
        let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)

        fileSystem.set(file, identity: "1:2", contents: Data("{}\n".utf8), modifiedAt: 2)
        #expect(reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date()).classification == .replacement)
        fileSystem.set(file, identity: "1:1", contents: Data("\n".utf8), modifiedAt: 3)
        let truncated = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date(timeIntervalSince1970: 20))
        #expect(truncated.classification == .truncation)
        #expect(truncated.cursor?.invalidationReason == "truncation")
        #expect(truncated.cursor?.invalidatedAt == DateCodec.iso(Date(timeIntervalSince1970: 20)))
        fileSystem.remove(file)
        #expect(reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date()).classification == .missing)
        fileSystem.set(file, identity: "2:2", contents: Data("{bad}\n".utf8), modifiedAt: 4)
        #expect(reader.read(file: file, routeIds: ["daily"], cursor: nil, now: Date()).classification == .malformedJSON)
    }

    @Test("authority gate requires a nonempty match and a continuous 48 hour window")
    func authorityGateBoundaryAndReset() {
        let start = Date(timeIntervalSince1970: 1_000)
        var cursor = AutomationScanCursor(
            rolloutIdentity: "1:1", committedByteOffset: 1, lastCompleteTurnId: nil,
            discoveredAt: DateCodec.iso(start), updatedAt: DateCodec.iso(start)
        )
        cursor = automationCursorRecordingComparison(cursor, matched: true, nonemptyCompletion: false, now: start)
        cursor = automationCursorRecordingComparison(cursor, matched: true, nonemptyCompletion: true, now: start.addingTimeInterval(1))
        #expect(!automationCursorIsAuthorityEligible(cursor, now: start.addingTimeInterval(48 * 60 * 60 - 1)))
        #expect(automationCursorIsAuthorityEligible(cursor, now: start.addingTimeInterval(48 * 60 * 60)))
        cursor = automationCursorRecordingComparison(cursor, matched: false, nonemptyCompletion: true, now: start.addingTimeInterval(48 * 60 * 60 + 1))
        #expect(!automationCursorIsAuthorityEligible(cursor, now: start.addingTimeInterval(96 * 60 * 60)))
    }

    @Test("serialized persistence skips unchanged state and critical save preempts progress")
    func persistenceCoordinatorOrdering() throws {
        let scheduler = Task5ManualScheduler()
        let recorder = Task5StateRecorder()
        let coordinator = SerializedStatePersistenceCoordinator(
            maximumCoalescingDelay: 5,
            scheduler: scheduler,
            persist: recorder.persist
        )
        var state = defaultBridgeState()
        try coordinator.save(state, urgency: .critical)
        try coordinator.save(state, urgency: .critical)
        #expect(recorder.snapshots.count == 1)

        state.codexSession.lastPromptAt = "2026-08-05T00:00:00.000Z"
        try coordinator.save(state, urgency: .noncritical)
        #expect(recorder.snapshots.count == 1)
        state.lastProcessedRowId = 9
        try coordinator.save(state, urgency: .critical)
        #expect(recorder.snapshots.count == 2)
        #expect(recorder.snapshots.last?.lastProcessedRowId == 9)
        #expect(recorder.snapshots.last?.codexSession.lastPromptAt == "2026-08-05T00:00:00.000Z")
        scheduler.runAll()
        #expect(recorder.snapshots.count == 2)
    }

    @Test("noncritical persistence failure is retryable and clean shutdown flushes pending state")
    func persistenceFailureRetryAndShutdown() throws {
        let scheduler = Task5ManualScheduler()
        let recorder = Task5FailOnceStateRecorder()
        let coordinator = SerializedStatePersistenceCoordinator(
            maximumCoalescingDelay: 5,
            scheduler: scheduler,
            persist: recorder.persist
        )
        var state = defaultBridgeState()
        state.codexSession.lastPromptAt = "2026-08-05T01:00:00.000Z"
        try coordinator.save(state, urgency: .noncritical)
        scheduler.runAll()
        #expect(recorder.attempts == 1)
        try coordinator.save(state, urgency: .noncritical)
        scheduler.runAll()
        #expect(recorder.attempts == 2)
        #expect(recorder.snapshots.last == state)

        state.codexSession.lastPromptAt = "2026-08-05T01:00:01.000Z"
        try coordinator.save(state, urgency: .noncritical)
        try coordinator.flushForCleanShutdown()
        #expect(recorder.snapshots.last == state)
    }

    @Test("configuration provider performs zero content reads for 100 unchanged checks and recovers")
    func configurationCacheIdentityAndRecovery() throws {
        let paths = makeTestRuntimePaths()
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let defaultConfig = config
        let data = try JSONEncoder.pretty.encode(config)
        let source = Task5MemoryConfigurationSource(identity: "1:1", modifiedAt: 1, size: UInt64(data.count), data: data)
        let provider = CachedBridgeConfigurationProvider(source: source, defaultValue: { defaultConfig })
        #expect(try provider.load().pollIntervalMs == config.pollIntervalMs)
        source.resetReadCount()
        for _ in 0..<100 { _ = try provider.load() }
        #expect(source.contentReadCount == 0)

        config.pollIntervalMs = 3_000
        let changed = try JSONEncoder.pretty.encode(config)
        source.replace(identity: "1:2", modifiedAt: 1, data: changed)
        #expect(try provider.load().pollIntervalMs == 3_000)
        source.replace(identity: "1:3", modifiedAt: 1, data: Data("{".utf8))
        #expect(throws: Error.self) { _ = try provider.load() }
        source.replace(identity: "1:4", modifiedAt: 1, data: changed)
        #expect(try provider.load().pollIntervalMs == 3_000)
        source.metadataValue = nil
        #expect(try provider.load().pollIntervalMs == defaultConfig.pollIntervalMs)
        source.replace(identity: "1:5", modifiedAt: 1, data: changed)
        #expect(try provider.load().pollIntervalMs == 3_000)
    }

    @Test("shadow cursor persists only after delivery and restart replay is watermarked")
    func cursorCrashOrderingAfterSendBeforeCursorSave() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        let automationId = "daily"
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
        try writeAutomationDeliverySessionFixture(
            paths: paths,
            automationId: automationId,
            sessionId: "019fd000-0000-7000-8000-000000000001",
            fileStamp: "2026-08-05T07-00-00",
            completedAt: "2026-08-05T11:00:00.000Z",
            message: "Daily result."
        )
        let sink = AutomationDeliveryRecordingSink()
        var mustFailCursorSave = true
        let applier: BridgeStateMutationApplier = { mutation in
            let before = try stores.state.load()
            var proposed = before
            mutation(&proposed)
            if mustFailCursorSave, proposed.automationScanCursors != before.automationScanCursors {
                mustFailCursorSave = false
                throw Task5TestError.cursorSave
            }
            return try stores.state.update { state in mutation(&state) }
        }
        await #expect(throws: Task5TestError.self) {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths,
                stores: stores,
                replySink: sink,
                now: Date(timeIntervalSince1970: 1_785_928_400),
                maximumFilesToRead: 10,
                automationScanMode: .shadow,
                applyStateMutation: applier
            )
        }
        #expect(sink.snapshot().map(\.text) == ["Daily result."])
        #expect(try stores.state.load().automationRoutes?.first?.lastDeliveredSessionId == "019fd000-0000-7000-8000-000000000001")
        #expect(try stores.state.load().automationScanCursors == nil)

        let restartSink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths,
            stores: stores,
            replySink: restartSink,
            now: Date(timeIntervalSince1970: 1_785_928_401),
            maximumFilesToRead: 10,
            automationScanMode: .shadow
        )
        #expect(restartSink.snapshot().isEmpty)
        #expect(try stores.state.load().automationScanCursors?[automationId] != nil)
    }

    @Test("service performs zero config reads and state writes across 100 idle ticks")
    func serviceIdleIOGate() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.allowedSender = "+15550100"
        let defaultConfig = config
        let configData = try JSONEncoder.pretty.encode(config)
        let source = Task5MemoryConfigurationSource(
            identity: "9:9", modifiedAt: 1, size: UInt64(configData.count), data: configData
        )
        let provider = CachedBridgeConfigurationProvider(source: source, defaultValue: { defaultConfig })
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.config.save(config)
        var seededState = defaultBridgeState()
        seededState.codexSurfaceCheck = CodexSurfaceCheckState(
            lastCheckedAt: DateCodec.iso(),
            lastOutcomeKind: "verified"
        )
        try stores.state.save(seededState)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            configProvider: provider,
            makeSource: { _ in Task5EmptyMessageSource() },
            makeReplySink: { _ in Task5NoopReplySink() },
            makeCodex: { _ in Task5NoopCodexBackend() },
            metrics: metrics
        )
        try await service.initialize()
        _ = try await service.tick()
        source.resetReadCount()
        let baselineWrites = metrics.snapshot().metrics.stateWrites
        for _ in 0..<100 { _ = try await service.tick() }
        #expect(source.contentReadCount == 0)
        #expect(metrics.snapshot().metrics.stateWrites == baselineWrites)
    }

    @Test("cursor authority falls back to legacy for a replaced rollout")
    func replacementForcesLegacyAuthorityForThePass() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        let route = automationDeliveryRoute(automationId: "daily")
        try stores.state.save(automationDeliveryState(routes: [route]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000010",
            fileStamp: "2026-08-05T07-00-10",
            completedAt: "2026-08-05T11:00:10.000Z", message: "first"
        )
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_928_410), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .shadow
        )
        try stores.state.update { state in
            state.automationScanCursors?["daily"]?.matchWindowStartedAt = "2026-08-01T00:00:00.000Z"
            state.automationScanCursors?["daily"]?.matchedNonemptyCompletion = true
        }
        let oldFiles = try LocalAutomationRolloutFileSystem().discover(in: paths.codexSessionsDir)
        for file in oldFiles { try FileManager.default.removeItem(at: file) }
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000011",
            fileStamp: "2026-08-05T07-00-11",
            completedAt: "2026-08-05T11:00:11.000Z", message: "replacement"
        )
        let before = metrics.snapshot().metrics.automationScanCount
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_928_411), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .cursor
        )
        #expect(metrics.snapshot().metrics.automationScanCount - before == 2)
    }

    @Test("eligible cursor mode reads only appends and then zero bytes for 100 idle scans")
    func cursorModeSteadyStateGate() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        let file = try writeAutomationHeartbeatThreadFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000020",
            turns: [(turnId: "turn-1", completedAt: "2026-08-05T11:00:20.000Z", message: "first")]
        )
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_928_420), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .shadow
        )
        try stores.state.update { state in
            state.automationScanCursors?["daily"]?.matchWindowStartedAt = "2026-08-01T00:00:00.000Z"
            state.automationScanCursors?["daily"]?.matchedNonemptyCompletion = true
        }
        let append = Data("""
        {"type":"event_msg","payload":{"type":"user_message","message":"<heartbeat>\\n<automation_id>daily</automation_id>\\n</heartbeat>"}}
        {"timestamp":"2026-08-05T11:00:21.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-2","last_agent_message":"second"}}

        """.utf8)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: append)
        try handle.close()
        let sink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: sink,
            now: Date(timeIntervalSince1970: 1_785_928_421), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .cursor
        )
        #expect(sink.snapshot().map(\.text) == ["second"])

        let baseline = metrics.snapshot().metrics
        for offset in 0..<100 {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_928_422 + Double(offset)), maximumFilesToRead: 10,
                metrics: metrics, automationScanMode: .cursor
            )
        }
        let after = metrics.snapshot().metrics
        #expect(after.automationRolloutBytesRead == baseline.automationRolloutBytesRead)
        #expect(after.stateWrites == baseline.stateWrites)
    }
}

private enum Task5TestError: Error { case cursorSave }

private final class Task5EmptyMessageSource: MessageSource, @unchecked Sendable {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

private struct Task5NoopReplySink: ReplySink {
    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        OutboundDeliveryEvidence(transport: "test")
    }
    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        OutboundDeliveryEvidence(transport: "test")
    }
}

private final class Task5NoopCodexBackend: CodexBackend, @unchecked Sendable {
    func invoke(_ request: PromptRequest, sessionId: String?, onEvent: (@Sendable (CodexStreamEvent) -> Void)?) async throws -> CodexResponse {
        CodexResponse(text: "unused", sessionId: sessionId, stdout: "", stderr: "", args: [], outputPath: "")
    }
}

private final class Task5MemoryRolloutFileSystem: AutomationRolloutFileSystem, @unchecked Sendable {
    struct Entry { var metadata: AutomationRolloutFileMetadata; var data: Data }
    private let lock = NSLock()
    private var entries: [URL: Entry] = [:]
    private(set) var bytesRead: UInt64 = 0

    func set(_ url: URL, identity: String, contents: Data, modifiedAt: UInt64) {
        lock.lock(); defer { lock.unlock() }
        entries[url] = Entry(metadata: .init(identity: identity, size: UInt64(contents.count), modificationStamp: modifiedAt), data: contents)
    }
    func append(_ url: URL, _ data: Data, modifiedAt: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[url] else { return }
        entry.data.append(data)
        entry.metadata.size = UInt64(entry.data.count)
        entry.metadata.modificationStamp = modifiedAt
        entries[url] = entry
    }
    func remove(_ url: URL) { lock.lock(); entries[url] = nil; lock.unlock() }
    func resetReadCount() { lock.lock(); bytesRead = 0; lock.unlock() }
    func discover(in directory: URL) throws -> [URL] { lock.lock(); defer { lock.unlock() }; return entries.keys.sorted { $0.path < $1.path } }
    func metadata(for file: URL) throws -> AutomationRolloutFileMetadata? { lock.lock(); defer { lock.unlock() }; return entries[file]?.metadata }
    func read(file: URL, offset: UInt64, length: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[file] else { throw CocoaError(.fileNoSuchFile) }
        let start = min(Int(offset), entry.data.count)
        let end = min(start + length, entry.data.count)
        let result = entry.data.subdata(in: start..<end)
        bytesRead += UInt64(result.count)
        return result
    }
}

private final class Task5ManualScheduler: StatePersistenceScheduling, @unchecked Sendable {
    private var actions: [Task5ScheduledAction] = []
    func schedule(after delay: TimeInterval, _ action: @escaping @Sendable () -> Void) -> any StatePersistenceScheduledTask {
        let item = Task5ScheduledAction(action)
        actions.append(item)
        return item
    }
    func runAll() { let pending = actions; actions.removeAll(); pending.forEach { $0.run() } }
}

private final class Task5ScheduledAction: StatePersistenceScheduledTask, @unchecked Sendable {
    private let action: @Sendable () -> Void
    private var canceled = false
    init(_ action: @escaping @Sendable () -> Void) { self.action = action }
    func cancel() { canceled = true }
    func run() { if !canceled { action() } }
}

private final class Task5StateRecorder: @unchecked Sendable {
    private(set) var snapshots: [BridgeState] = []
    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in self?.snapshots.append(state) }
}

private final class Task5FailOnceStateRecorder: @unchecked Sendable {
    private(set) var attempts = 0
    private(set) var snapshots: [BridgeState] = []
    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in
        guard let self else { return }
        self.attempts += 1
        if self.attempts == 1 { throw Task5TestError.cursorSave }
        self.snapshots.append(state)
    }
}

private final class Task5MemoryConfigurationSource: BridgeConfigurationSource, @unchecked Sendable {
    var metadataValue: BridgeConfigurationFileMetadata?
    var data: Data
    private(set) var contentReadCount = 0
    init(identity: String, modifiedAt: UInt64, size: UInt64, data: Data) {
        metadataValue = .init(identity: identity, modificationStamp: modifiedAt, size: size)
        self.data = data
    }
    func metadata() throws -> BridgeConfigurationFileMetadata? { metadataValue }
    func read() throws -> Data { contentReadCount += 1; return data }
    func replace(identity: String, modifiedAt: UInt64, data: Data) {
        self.data = data
        metadataValue = .init(identity: identity, modificationStamp: modifiedAt, size: UInt64(data.count))
    }
    func resetReadCount() { contentReadCount = 0 }
}
