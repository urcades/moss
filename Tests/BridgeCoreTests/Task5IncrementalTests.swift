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

    @Test("unchanged Messages database skips 100 idle queries and a WAL change re-enables fetching")
    func messagesDatabaseIdleQueryGate() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(config)
        var seeded = defaultBridgeState()
        seeded.codexSurfaceCheck = CodexSurfaceCheckState(lastCheckedAt: DateCodec.iso(), lastOutcomeKind: "verified")
        try stores.state.save(seeded)
        let source = Task5CountingEmptyMessageSource()
        let snapshots = Task5MessagesDatabaseSnapshotBox()
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            messagesDatabaseSnapshot: { _ in snapshots.value },
            makeReplySink: { _ in Task5NoopReplySink() },
            makeCodex: { _ in Task5NoopCodexBackend() }
        )
        try await service.initialize()

        _ = try await service.tick()
        for _ in 0..<100 { _ = try await service.tick() }
        #expect(source.fetchCount == 1)

        snapshots.advanceWAL()
        _ = try await service.tick()
        #expect(source.fetchCount == 2)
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
        let replacementSink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: replacementSink,
            now: Date(timeIntervalSince1970: 1_785_928_411), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .cursor
        )
        #expect(metrics.snapshot().metrics.automationScanCount - before == 2)
        #expect(replacementSink.snapshot().map(\.text) == ["replacement"])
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

    @Test("shadow mode keeps legacy authority while reading zero unchanged rollout bytes")
    func shadowModeSteadyStateGate() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        _ = try writeAutomationHeartbeatThreadFixture(
            paths: paths,
            automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000025",
            turns: [(turnId: "turn-1", completedAt: "2026-08-05T11:00:25.000Z", message: "first")]
        )
        let sink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: sink,
            now: Date(timeIntervalSince1970: 1_785_928_425), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .shadow
        )
        #expect(sink.snapshot().map(\.text) == ["first"])

        let baseline = metrics.snapshot().metrics
        for offset in 0..<100 {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_928_426 + Double(offset)), maximumFilesToRead: 10,
                metrics: metrics, automationScanMode: .shadow
            )
        }
        let after = metrics.snapshot().metrics
        #expect(after.automationRolloutBytesRead == baseline.automationRolloutBytesRead)
        #expect(after.stateWrites == baseline.stateWrites)
    }

    @Test("shadow idle reuse treats a route with no rollout as a comparable empty decision")
    func shadowModeIgnoresHistoricalRouteWithoutRollout() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.state.save(automationDeliveryState(routes: [
            automationDeliveryRoute(automationId: "daily"),
            automationDeliveryRoute(automationId: "historical")
        ]))
        _ = try writeAutomationHeartbeatThreadFixture(
            paths: paths,
            automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000026",
            turns: [(turnId: "turn-1", completedAt: "2026-08-05T11:00:26.000Z", message: "first")]
        )
        let sink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: sink,
            now: Date(timeIntervalSince1970: 1_785_928_426), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .shadow
        )
        #expect(sink.snapshot().map(\.text) == ["first"])

        let baseline = metrics.snapshot().metrics
        for offset in 0..<100 {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_928_427 + Double(offset)), maximumFilesToRead: 10,
                metrics: metrics, automationScanMode: .shadow
            )
        }
        let after = metrics.snapshot().metrics
        #expect(after.automationRolloutBytesRead == baseline.automationRolloutBytesRead)
        #expect(after.stateWrites == baseline.stateWrites)
        #expect(try stores.state.load().automationScanCursors?["historical"] == nil)
    }

    @Test("operator rollback to legacy ignores eligible cursor state without migration")
    func manualRollbackToLegacyNeedsNoCursorMigration() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var state = automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")])
        state.automationScanCursors = ["daily": AutomationScanCursor(
            rolloutIdentity: "stale-authoritative-identity",
            committedByteOffset: 99_999,
            lastCompleteTurnId: "stale-turn",
            discoveredAt: "2026-08-01T00:00:00.000Z",
            updatedAt: "2026-08-05T11:59:59.000Z",
            matchWindowStartedAt: "2026-08-01T00:00:00.000Z",
            lastMatchAt: "2026-08-05T11:59:59.000Z",
            matchedNonemptyCompletion: true
        )]
        try stores.state.save(state)
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000099",
            fileStamp: "2026-08-05T07-00-99",
            completedAt: "2026-08-05T11:59:59.000Z", message: "legacy rollback result"
        )
        let sink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: sink,
            now: Date(timeIntervalSince1970: 1_785_931_199), maximumFilesToRead: 10,
            automationScanMode: .legacy
        )
        #expect(sink.snapshot().map(\.text) == ["legacy rollback result"])
        #expect(try stores.state.load().automationScanCursors?["daily"]?.rolloutIdentity == "stale-authoritative-identity")
    }

    @Test("invalid bootstrap observations revoke cursor authority on every unchanged pass")
    func invalidBootstrapObservationForcesPersistentFallback() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000150",
            fileStamp: "2026-08-05T10-00-00",
            completedAt: "2026-08-05T14:00:00.000Z", message: "baseline"
        )
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_938_400), maximumFilesToRead: 10,
            metrics: metrics, automationScanMode: .shadow
        )
        try stores.state.update { state in
            state.automationScanCursors?["daily"]?.matchWindowStartedAt = "2026-08-01T00:00:00.000Z"
            state.automationScanCursors?["daily"]?.matchedNonemptyCompletion = true
        }
        let malformed = paths.codexSessionsDir
            .appendingPathComponent("2026/08/05", isDirectory: true)
            .appendingPathComponent("rollout-malformed-bootstrap.jsonl")
        try FileManager.default.createDirectory(at: malformed.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"type\":17}\n".utf8).write(to: malformed)

        for offset in 0..<2 {
            let before = metrics.snapshot().metrics.automationScanCount
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_938_401 + Double(offset)), maximumFilesToRead: 10,
                metrics: metrics, automationScanMode: .cursor
            )
            #expect(metrics.snapshot().metrics.automationScanCount - before == 2)
        }
        #expect(try stores.state.load().automationRolloutObservations?.values.first { $0.classification == "unsupportedEventShape" } != nil)
    }

    @Test("successful transport followed by persistence failure keeps the automation watermark")
    func postTransportPersistenceFailureNeverRollsBackWatermark() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        let automationId = "daily"
        let sessionId = "019fd000-0000-7000-8000-000000000151"
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: automationId)]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: automationId, sessionId: sessionId,
            fileStamp: "2026-08-05T10-00-01",
            completedAt: "2026-08-05T14:00:01.000Z", message: "sent once"
        )
        var transportSucceeded = false
        await #expect(throws: OutboundPostTransportPersistenceError.self) {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_938_401), maximumFilesToRead: 10,
                automationScanMode: .legacy,
                sendDelivery: { _ in
                    transportSucceeded = true
                    throw OutboundPostTransportPersistenceError(Task5TestError.cursorSave)
                }
            )
        }
        #expect(transportSucceeded)
        #expect(try stores.state.load().automationRoutes?.first?.lastDeliveredSessionId == sessionId)

        let restartSink = AutomationDeliveryRecordingSink()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: restartSink,
            now: Date(timeIntervalSince1970: 1_785_938_402), maximumFilesToRead: 10,
            automationScanMode: .legacy
        )
        #expect(restartSink.snapshot().isEmpty)
    }

    @Test("shared parser continuity preserves each automation's independent gate window")
    func sharedRolloutDoesNotTransferAuthorityEvidence() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        var youngerRoute = automationDeliveryRoute(automationId: "younger")
        youngerRoute.createdAt = "2026-05-11T00:00:00.000Z"
        var olderRoute = automationDeliveryRoute(automationId: "older")
        olderRoute.createdAt = "2026-05-12T00:00:00.000Z"
        try stores.state.save(automationDeliveryState(routes: [youngerRoute, olderRoute]))
        let file = try writeTask5SharedAutomationRollout(paths: paths)
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_938_410), maximumFilesToRead: 10,
            automationScanMode: .shadow
        )
        let youngerWindow = "2026-08-05T13:30:00.000Z"
        try stores.state.update { state in
            state.automationScanCursors?["older"]?.matchWindowStartedAt = "2026-08-01T00:00:00.000Z"
            state.automationScanCursors?["older"]?.matchedNonemptyCompletion = true
            state.automationScanCursors?["younger"]?.matchWindowStartedAt = youngerWindow
            state.automationScanCursors?["younger"]?.matchedNonemptyCompletion = true
        }
        let append = Data("""
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: younger"}}
        {"timestamp":"2026-08-05T14:00:11.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"younger-2","last_agent_message":"younger second"}}

        """.utf8)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: append)
        try handle.close()
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_938_411), maximumFilesToRead: 10,
            automationScanMode: .shadow
        )
        let younger = try stores.state.load().automationScanCursors?["younger"]
        #expect(younger?.matchWindowStartedAt == youngerWindow)
        #expect(younger.map { automationCursorIsAuthorityEligible($0, now: Date(timeIntervalSince1970: 1_785_938_411)) } == false)
    }

    @Test("accepted prompt persists its inbound cursor and recovery batch atomically")
    func acceptedPromptHasNoDurableCursorOnlyCrashState() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.allowedSender = "+15550100"
        config.batchWindowMs = 60_000
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(config)
        var seeded = defaultBridgeState()
        seeded.codexSurfaceCheck = CodexSurfaceCheckState(lastCheckedAt: DateCodec.iso(), lastOutcomeKind: "verified")
        try stores.state.save(seeded)
        let message = MessageItem(
            rowId: 41,
            guid: "atomic-prompt-41",
            text: "Keep this prompt recoverable.",
            handleId: "+15550100",
            service: "iMessage",
            receivedAt: "2026-08-05T12:00:00.000Z",
            attachments: []
        )
        let source = Task5QueuedMessageSource(messages: [message])
        let crashWriter = Task5CrashAfterDurableInboundState(store: stores.state, rowId: 41)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in Task5NoopReplySink() },
            makeCodex: { _ in Task5NoopCodexBackend() },
            now: { Date(timeIntervalSince1970: 1_785_931_200) },
            statePersistenceWriter: crashWriter.persist
        )
        try await service.initialize()
        crashWriter.armed = true
        await #expect(throws: Error.self) {
            _ = try await service.tick()
        }

        let durable = try stores.state.load()
        #expect(durable.lastProcessedRowId == 41)
        #expect(durable.lastProcessedGuid == "atomic-prompt-41")
        #expect(durable.pendingBatches?.flatMap(\.items).map(\.guid) == ["atomic-prompt-41"])
        #expect(crashWriter.matchedSnapshots == 1)
    }

    @Test("failed pre-send persistence prevents outbound delivery and is visible")
    func outboundCriticalPersistenceFailureStopsSend() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.allowedSender = "+15550100"
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(config)
        try stores.state.save(defaultBridgeState())
        let sink = Task5CountingReplySink()
        let persistence = Task5SwitchableStatePersistence(store: stores.state)
        let service = BridgeService(
            paths: paths,
            stores: stores,
            makeSource: { _ in Task5EmptyMessageSource() },
            makeReplySink: { _ in sink },
            makeCodex: { _ in Task5NoopCodexBackend() },
            statePersistenceWriter: persistence.persist
        )
        try await service.initialize()
        persistence.failWrites = true

        await #expect(throws: Error.self) {
            _ = try await service.sendReplyRecording(
                sink,
                recipient: "+15550100",
                service: "iMessage",
                text: "must not send"
            )
        }
        #expect(sink.sendCount == 0)
    }

    @Test("nonthrowing lifecycle mutations report critical persistence failures through the injected sink")
    func nonpropagatingPersistenceFailureUsesExplicitSink() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        try stores.state.save(defaultBridgeState())
        let persistence = Task5SwitchableStatePersistence(store: stores.state)
        let failures = Task5CriticalFailureRecorder()
        let service = BridgeService(
            paths: paths, stores: stores,
            makeSource: { _ in Task5EmptyMessageSource() },
            makeReplySink: { _ in Task5NoopReplySink() },
            makeCodex: { _ in Task5NoopCodexBackend() },
            statePersistenceWriter: persistence.persist,
            criticalPersistenceFailureSink: failures.record
        )
        try await service.initialize()
        persistence.failWrites = true

        let result: Void? = service.attemptCriticalStateMutation { state in
            state.lastProcessedGuid = "must-not-publish"
        }
        #expect(result == nil)
        #expect(failures.count == 1)
        #expect(service.state.lastProcessedGuid == nil)
        #expect(try stores.state.load().lastProcessedGuid == nil)
    }

    @Test("background progress post-transport persistence failure stops the service without a second send")
    func nonpropagatingProgressUnwrapsPostTransportCriticalFailure() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        var config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        config.allowedSender = "+15550100"
        config.pollIntervalMs = 100
        config.batchWindowMs = 1
        config.longTaskProgressIntervalMs = 1
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(config)
        var initial = defaultBridgeState()
        initial.codexSurfaceCheck = CodexSurfaceCheckState(
            lastCheckedAt: "2026-08-06T12:00:00.000Z",
            lastOutcomeKind: "verified"
        )
        try stores.state.save(initial)
        let termination = RuntimeTerminationController()
        let message = MessageItem(
            rowId: 81,
            guid: "background-progress-81",
            text: "Run a harmless probe.",
            handleId: "+15550100",
            service: "iMessage",
            receivedAt: "2026-08-05T12:00:00.000Z",
            attachments: []
        )
        let source = Task5TerminateOnSecondFetchSource(message: message, termination: termination)
        let sink = Task5CountingReplySink()
        let backend = Task5CancellableProgressBackend()
        let persistence = Task5FailOnceCompletedOutboundPersistence(store: stores.state)
        let failures = Task5CriticalFailureRecorder()
        let clock = Task5AdvancingClock(start: Date(timeIntervalSince1970: 1_785_950_400))
        let service = BridgeService(
            paths: paths, stores: stores,
            makeSource: { _ in source },
            makeReplySink: { _ in sink },
            makeCodex: { _ in backend },
            now: clock.now,
            statePersistenceWriter: persistence.persist,
            criticalPersistenceFailureSink: failures.record
        )
        defer { service.stop() }

        do {
            try await service.runForever(termination: termination)
        } catch {
            // The coordinator can surface its already-recorded deferred write
            // error at the runtime boundary. This test targets whether the
            // nonpropagating path also enters the service's critical stop path.
        }

        #expect(source.fetchCount == 1)
        #expect(sink.texts == ["Background progress"])
        #expect(failures.count == 1)
        #expect(backend.wasCancelled)
        #expect(persistence.failedCompletionCount == 1)
    }

    @Test("post-transport persistence failure is typed and does not send again")
    func serviceClassifiesPostTransportPersistenceFailure() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.config.save(defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo"))
        try stores.state.save(defaultBridgeState())
        let sink = Task5CountingReplySink()
        let persistence = Task5RejectCompletedOutboundPersistence(store: stores.state)
        let service = BridgeService(
            paths: paths, stores: stores,
            makeSource: { _ in Task5EmptyMessageSource() },
            makeReplySink: { _ in sink },
            makeCodex: { _ in Task5NoopCodexBackend() },
            statePersistenceWriter: persistence.persist
        )
        try await service.initialize()

        await #expect(throws: OutboundPostTransportPersistenceError.self) {
            _ = try await service.sendReplyRecording(
                sink,
                recipient: "+15550100",
                service: "iMessage",
                text: "send exactly once"
            )
        }
        #expect(sink.sendCount == 1)
        #expect(try stores.state.load().lastOutboundSend?.status == "queued")
    }

    @Test("same-inode truncate-regrow cannot masquerade as an append")
    func appendContinuityRejectsRewrittenPrefix() throws {
        let fileSystem = Task5MemoryRolloutFileSystem()
        let file = URL(fileURLWithPath: "/sessions/rollout-continuity.jsonl")
        let first = """
        {"type":"session_meta","payload":{"id":"session-a"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}
        {"timestamp":"2026-08-05T10:00:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"first"}}

        """
        fileSystem.set(file, identity: "8:8", contents: Data(first.utf8), modifiedAt: 1)
        let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)
        let initial = reader.read(file: file, routeIds: ["daily"], cursor: nil, now: Date(timeIntervalSince1970: 1))
        let cursor = try #require(initial.cursor)
        let rewrittenPrefix = first.replacingOccurrences(of: "first", with: "other")
        let appended = """
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}
        {"timestamp":"2026-08-05T10:00:01.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-2","last_agent_message":"second"}}

        """
        fileSystem.set(file, identity: "8:8", contents: Data((rewrittenPrefix + appended).utf8), modifiedAt: 2)

        let result = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date(timeIntervalSince1970: 2))
        #expect(result.classification == .replacement)
        #expect(result.runs.isEmpty)
    }

    @Test("append continuity uses a SHA-256 digest across a four-kibibyte boundary")
    func appendContinuityRejectsRewriteOutsideLegacyBoundary() throws {
        let fileSystem = Task5MemoryRolloutFileSystem()
        let file = URL(fileURLWithPath: "/sessions/rollout-strong-continuity.jsonl")
        let initialText = """
        {"type":"session_meta","payload":{"id":"session-strong","padding":"\(String(repeating: "a", count: 6_000))"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}
        {"timestamp":"2026-08-05T14:10:00.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-1","last_agent_message":"first"}}

        """
        var rewritten = Data(initialText.utf8)
        fileSystem.set(file, identity: "18:18", contents: rewritten, modifiedAt: 1)
        let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)
        let first = reader.read(file: file, routeIds: ["daily"], cursor: nil, now: Date(timeIntervalSince1970: 1))
        let cursor = try #require(first.cursor)
        #expect(cursor.continuityEvidenceVersion == 2)
        #expect(cursor.committedBoundaryLength == 4_096)
        #expect(cursor.committedBoundaryFingerprint?.count == 64)

        rewritten[rewritten.count - 1_000] = rewritten[rewritten.count - 1_000] == 0x61 ? 0x62 : 0x61
        rewritten.append(Data("""
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}
        {"timestamp":"2026-08-05T14:10:01.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"turn-2","last_agent_message":"second"}}

        """.utf8))
        fileSystem.set(file, identity: "18:18", contents: rewritten, modifiedAt: 2)
        let result = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date(timeIntervalSince1970: 2))
        #expect(result.classification == .replacement)
        #expect(result.runs.isEmpty)
    }

    @Test("configuration reload retries when metadata changes during content read")
    func configurationReadUsesStableSnapshot() throws {
        let paths = makeTestRuntimePaths()
        var first = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        first.pollIntervalMs = 1_000
        var second = first
        second.pollIntervalMs = 2_000
        let defaultConfig = first
        let firstData = try JSONEncoder.pretty.encode(first)
        let secondData = try JSONEncoder.pretty.encode(second)
        let source = Task5MemoryConfigurationSource(identity: "4:1", modifiedAt: 1, size: UInt64(firstData.count), data: firstData)
        source.mutateOnNextRead(identity: "4:2", modifiedAt: 2, data: secondData)
        let provider = CachedBridgeConfigurationProvider(source: source, defaultValue: { defaultConfig })

        #expect(try provider.load().pollIntervalMs == 2_000)
        #expect(source.contentReadCount == 2)
        _ = try provider.load()
        #expect(source.contentReadCount == 2)
    }

    @Test("configuration symlinks follow target identity and detect target-only replacement")
    func configurationSymlinkTracksTargetMetadata() throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let target = paths.stateDir.appendingPathComponent("linked-config-target.json")
        var first = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        first.pollIntervalMs = 1_000
        var second = first
        second.pollIntervalMs = 2_000
        let defaultConfig = first
        try JSONEncoder.pretty.encode(first).write(to: target, options: .atomic)
        try FileManager.default.createSymbolicLink(at: paths.configPath, withDestinationURL: target)
        let provider = CachedBridgeConfigurationProvider(url: paths.configPath, defaultValue: { defaultConfig })
        #expect(try provider.load().pollIntervalMs == 1_000)
        let originalModificationDate = try #require(
            FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate] as? Date
        )
        try JSONEncoder.pretty.encode(second).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: originalModificationDate], ofItemAtPath: target.path)
        #expect(try provider.load().pollIntervalMs == 2_000)
    }

    @Test("a dangling configuration symlink is invalid instead of selecting defaults")
    func danglingConfigurationSymlinkIsRejected() throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let missingTarget = paths.stateDir.appendingPathComponent("missing-linked-config.json")
        try FileManager.default.createSymbolicLink(at: paths.configPath, withDestinationURL: missingTarget)
        let fallback = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let provider = CachedBridgeConfigurationProvider(url: paths.configPath, defaultValue: { fallback })

        #expect(throws: Error.self) { _ = try provider.load() }
    }

    @Test("newer invalidation dominates an older higher offset for the same identity")
    func newerCursorInvalidationCannotBeResurrected() throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let store = RuntimeStores(paths: paths).state
        var tombstone = AutomationScanCursor(
            rolloutIdentity: "9:9",
            committedByteOffset: 10,
            lastCompleteTurnId: "turn-old",
            discoveredAt: "2026-08-05T00:00:00.000Z",
            updatedAt: "2026-08-05T02:00:00.000Z",
            invalidationReason: "replacement",
            invalidatedAt: "2026-08-05T02:00:00.000Z"
        )
        var disk = defaultBridgeState()
        disk.automationScanCursors = ["daily": tombstone]
        try store.save(disk)
        tombstone.committedByteOffset = 10_000
        tombstone.lastCompleteTurnId = "turn-stale"
        tombstone.updatedAt = "2026-08-05T01:00:00.000Z"
        tombstone.invalidationReason = nil
        tombstone.invalidatedAt = nil
        var stale = defaultBridgeState()
        stale.automationScanCursors = ["daily": tombstone]
        try store.save(stale)

        let merged = try store.load().automationScanCursors?["daily"]
        #expect(merged?.invalidatedAt == "2026-08-05T02:00:00.000Z")
        #expect(merged?.committedByteOffset == 10)
        #expect(merged?.lastCompleteTurnId == "turn-old")
    }

    @Test("config ctime change reloads a same-identity same-size restored-mtime edit")
    func configurationCacheUsesChangeTime() throws {
        let paths = makeTestRuntimePaths()
        var first = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        first.pollIntervalMs = 1_000
        var second = first
        second.pollIntervalMs = 2_000
        let firstData = try JSONEncoder.pretty.encode(first)
        let secondData = try JSONEncoder.pretty.encode(second)
        #expect(firstData.count == secondData.count)
        let fallback = first
        let source = Task5MemoryConfigurationSource(
            identity: "5:5", modifiedAt: 9, changeAt: 10,
            size: UInt64(firstData.count), data: firstData
        )
        let provider = CachedBridgeConfigurationProvider(source: source, defaultValue: { fallback })
        #expect(try provider.load().pollIntervalMs == 1_000)
        source.replace(identity: "5:5", modifiedAt: 9, changeAt: 11, data: secondData)
        #expect(try provider.load().pollIntervalMs == 2_000)
        #expect(source.contentReadCount == 2)
    }

    @Test("strict config metadata never accepts a collapsed zero identity")
    func configurationCacheRejectsUnavailableIdentity() throws {
        let paths = makeTestRuntimePaths()
        let config = defaultBridgeConfig(paths: paths, codexCommand: "/bin/echo")
        let data = try JSONEncoder.pretty.encode(config)
        let source = Task5MemoryConfigurationSource(
            identity: "0:0", modifiedAt: 1, changeAt: 1,
            size: UInt64(data.count), data: data
        )
        let provider = CachedBridgeConfigurationProvider(source: source, defaultValue: { config })
        #expect(throws: Error.self) { _ = try provider.load() }
        #expect(source.contentReadCount == 0)
    }

    @Test("cursor mode caches unrelated rollout observations for zero-byte idle scans")
    func unrelatedRolloutsReadZeroBytesAfterWarmup() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let metrics = RuntimeMetricsRecorder(role: .helper, snapshotDirectory: paths.runtimeMetricsDir)
        let stores = RuntimeStores(paths: paths, metrics: metrics)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000100",
            fileStamp: "2026-08-05T08-00-00",
            completedAt: "2026-08-05T12:00:00.000Z", message: "daily"
        )
        for index in 0..<8 {
            try writeAutomationDeliverySessionFixture(
                paths: paths, automationId: "unrouted-\(index)",
                sessionId: String(format: "019fd000-0000-7000-8000-%012d", 200 + index),
                fileStamp: String(format: "2026-08-05T08-00-%02d", index + 1),
                completedAt: String(format: "2026-08-05T12:00:%02d.000Z", index + 1),
                message: "unrelated"
            )
        }
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_931_300), maximumFilesToRead: 20,
            metrics: metrics, automationScanMode: .shadow
        )
        try stores.state.update { state in
            state.automationScanCursors?["daily"]?.matchWindowStartedAt = "2026-08-01T00:00:00.000Z"
            state.automationScanCursors?["daily"]?.matchedNonemptyCompletion = true
        }
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_931_301), maximumFilesToRead: 20,
            metrics: metrics, automationScanMode: .cursor
        )
        let baseline = metrics.snapshot().metrics
        let baselineObservations = try stores.state.load().automationRolloutObservations
        for offset in 0..<100 {
            _ = try await forwardCompletedAutomationRunsOnce(
                paths: paths, stores: stores, replySink: Task5NoopReplySink(),
                now: Date(timeIntervalSince1970: 1_785_931_302 + Double(offset)), maximumFilesToRead: 20,
                metrics: metrics, automationScanMode: .cursor
            )
        }
        let after = metrics.snapshot().metrics
        #expect(after.automationRolloutBytesRead == baseline.automationRolloutBytesRead)
        #expect(after.stateWrites == baseline.stateWrites)
        let observations = try stores.state.load().automationRolloutObservations ?? [:]
        #expect(try stores.state.load().automationRolloutObservations == baselineObservations)
        #expect(observations.count == 8)
        let encoded = String(decoding: try JSONEncoder.pretty.encode(observations), as: UTF8.self)
        #expect(!encoded.contains(paths.codexSessionsDir.path))
    }

    @Test("shadow legacy scan cannot observe a rollout added after its captured candidate list")
    func shadowUsesOneStableCandidateSnapshot() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000300",
            fileStamp: "2026-08-05T09-00-00",
            completedAt: "2026-08-05T13:00:00.000Z", message: "first"
        )
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_934_800), maximumFilesToRead: 10,
            automationScanMode: .shadow
        )
        let racingFileSystem = Task5LateRolloutFileSystem(paths: paths)
        let sink = AutomationDeliveryRecordingSink()
        let result = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: sink,
            now: Date(timeIntervalSince1970: 1_785_934_801), maximumFilesToRead: 10,
            automationScanMode: .shadow, rolloutFileSystem: racingFileSystem
        )
        #expect(racingFileSystem.discoveryCount == 1)
        #expect(racingFileSystem.lateCreated)
        #expect(result.forwardedCount == 0)
        #expect(sink.snapshot().isEmpty)
        let cursorAfterRace = try stores.state.load().automationScanCursors?["daily"]
        #expect(cursorAfterRace?.matchWindowStartedAt == nil)
        #expect(cursorAfterRace?.lastMismatchAt == DateCodec.iso(Date(timeIntervalSince1970: 1_785_934_801)))
    }

    @Test("nested directory membership is stable across candidate enumeration")
    func nestedMembershipRaceResetsEvidence() async throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let stores = RuntimeStores(paths: paths)
        try stores.state.save(automationDeliveryState(routes: [automationDeliveryRoute(automationId: "daily")]))
        try writeAutomationDeliverySessionFixture(
            paths: paths, automationId: "daily",
            sessionId: "019fd000-0000-7000-8000-000000000350",
            fileStamp: "2026-08-05T09-10-00",
            completedAt: "2026-08-05T13:10:00.000Z", message: "first"
        )
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_935_400), maximumFilesToRead: 10,
            automationScanMode: .shadow
        )
        let racing = Task5NestedCaptureRaceFileSystem(paths: paths)
        _ = try await forwardCompletedAutomationRunsOnce(
            paths: paths, stores: stores, replySink: Task5NoopReplySink(),
            now: Date(timeIntervalSince1970: 1_785_935_401), maximumFilesToRead: 10,
            automationScanMode: .shadow, rolloutFileSystem: racing
        )
        #expect(racing.discoveryCount == 1)
        #expect(racing.lateCreated)
        let cursor = try stores.state.load().automationScanCursors?["daily"]
        #expect(cursor?.matchWindowStartedAt == nil)
        #expect(cursor?.lastMismatchAt == DateCodec.iso(Date(timeIntervalSince1970: 1_785_935_401)))
    }

    @Test("unrelated rollout observations are durably capped at 128 path-free entries")
    func unrelatedObservationCacheIsBounded() throws {
        let paths = makeTestRuntimePaths()
        try ensureRuntimeDirectories(paths)
        let store = RuntimeStores(paths: paths).state
        var state = defaultBridgeState()
        state.automationRolloutObservations = Dictionary(uniqueKeysWithValues: (0..<140).map { index in
            let key = "identity-\(index)"
            return (key, AutomationRolloutObservation(
                rolloutIdentity: key,
                committedByteOffset: UInt64(index),
                observedFileSize: UInt64(index),
                observedModificationStamp: UInt64(index),
                observedChangeStamp: UInt64(index),
                classification: IncrementalAutomationReadClassification.valid.rawValue,
                routeSetFingerprint: "routes",
                updatedAt: String(format: "2026-08-05T15:%02d:%02d.000Z", index / 60, index % 60)
            ))
        })
        try store.save(state)
        let persisted = try #require(try store.load().automationRolloutObservations)
        #expect(persisted.count == 128)
        let encoded = String(decoding: try JSONEncoder.pretty.encode(persisted), as: UTF8.self)
        #expect(!encoded.contains("/"))
        #expect(!encoded.contains("rollout-"))
    }

    @Test("failure exit cancels pending noncritical persistence without a clean flush")
    func failureExitDoesNotFlushProgress() throws {
        let scheduler = Task5ManualScheduler()
        let recorder = Task5StateRecorder()
        let coordinator = SerializedStatePersistenceCoordinator(
            maximumCoalescingDelay: 5,
            scheduler: scheduler,
            persist: recorder.persist
        )
        var state = defaultBridgeState()
        state.codexSession.lastPromptAt = "2026-08-05T14:00:00.000Z"
        try coordinator.save(state, urgency: .noncritical)
        coordinator.abandonForFailureExit()
        scheduler.runAll()
        #expect(recorder.snapshots.isEmpty)
    }

    @Test("split UTF-8 code point in a trailing JSONL fragment is reconstructed once")
    func unicodeSplitAppendIsReconstructed() throws {
        let fileSystem = Task5MemoryRolloutFileSystem()
        let file = URL(fileURLWithPath: "/sessions/rollout-unicode.jsonl")
        let prefix = """
        {"type":"session_meta","payload":{"id":"session-unicode"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: daily"}}

        """
        fileSystem.set(file, identity: "12:12", contents: Data(prefix.utf8), modifiedAt: 1)
        let reader = IncrementalAutomationRolloutReader(fileSystem: fileSystem)
        var cursor = try #require(reader.read(file: file, routeIds: ["daily"], cursor: nil, now: Date()).cursor)
        let line = Data("{\"timestamp\":\"2026-08-05T14:00:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-u\",\"last_agent_message\":\"café ☕️\"}}\n".utf8)
        let coffee = Data("☕️".utf8)
        let split = try #require(line.range(of: coffee)).lowerBound + 1
        fileSystem.append(file, line.prefix(split), modifiedAt: 2)
        let partial = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date())
        #expect(partial.runs.isEmpty)
        cursor = try #require(partial.cursor)
        fileSystem.append(file, line.suffix(from: split), modifiedAt: 3)
        let completed = reader.read(file: file, routeIds: ["daily"], cursor: cursor, now: Date())
        #expect(completed.runs.map(\.message) == ["café ☕️"])
    }
}

private func writeTask5SharedAutomationRollout(paths: RuntimePaths) throws -> URL {
    let directory = paths.codexSessionsDir.appendingPathComponent("2026/08/05", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("rollout-shared-automations.jsonl")
    let data = Data("""
    {"type":"session_meta","payload":{"id":"shared-session"}}
    {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: older"}}
    {"timestamp":"2026-08-05T14:00:09.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"older-1","last_agent_message":"older first"}}
    {"type":"event_msg","payload":{"type":"user_message","message":"Automation ID: younger"}}
    {"timestamp":"2026-08-05T14:00:10.000Z","type":"event_msg","payload":{"type":"task_complete","turn_id":"younger-1","last_agent_message":"younger first"}}

    """.utf8)
    try data.write(to: file, options: .atomic)
    return file
}

private enum Task5TestError: Error { case cursorSave }

private final class Task5EmptyMessageSource: MessageSource, @unchecked Sendable {
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] { [] }
}

private final class Task5CountingEmptyMessageSource: MessageSource, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var fetchCount: Int { lock.withLock { count } }
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        lock.withLock { count += 1 }
        return []
    }
}

private final class Task5MessagesDatabaseSnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var walStamp: UInt64 = 1
    var value: MessagesDatabaseFileSnapshot {
        lock.withLock {
            MessagesDatabaseFileSnapshot(
                database: MessagesDatabaseFileIdentity(identity: "1:1", size: 100, modificationStamp: 1, changeStamp: 1),
                writeAheadLog: MessagesDatabaseFileIdentity(identity: "1:2", size: walStamp, modificationStamp: walStamp, changeStamp: walStamp)
            )
        }
    }
    func advanceWAL() { lock.withLock { walStamp += 1 } }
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
    func directoryMetadata(for directory: URL) throws -> AutomationRolloutFileMetadata? {
        AutomationRolloutFileMetadata(identity: "memory-directory", size: 0, modificationStamp: 1, changeStamp: 1)
    }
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

private final class Task5LateRolloutFileSystem: AutomationRolloutFileSystem, @unchecked Sendable {
    private let local = LocalAutomationRolloutFileSystem()
    private let paths: RuntimePaths
    private var metadataCount = 0
    private(set) var discoveryCount = 0
    private(set) var lateCreated = false
    init(paths: RuntimePaths) { self.paths = paths }
    func discover(in directory: URL) throws -> [URL] {
        discoveryCount += 1
        return try local.discover(in: directory)
    }
    func directoryMetadata(for directory: URL) throws -> AutomationRolloutFileMetadata? {
        try local.directoryMetadata(for: directory)
    }
    func metadata(for file: URL) throws -> AutomationRolloutFileMetadata? {
        metadataCount += 1
        let result = try local.metadata(for: file)
        if metadataCount == 2 {
            try writeAutomationDeliverySessionFixture(
                paths: paths, automationId: "daily",
                sessionId: "019fd000-0000-7000-8000-000000000301",
                fileStamp: "2026-08-05T09-00-01",
                completedAt: "2026-08-05T13:00:01.000Z", message: "late"
            )
            lateCreated = true
        }
        return result
    }
    func read(file: URL, offset: UInt64, length: Int) throws -> Data {
        try local.read(file: file, offset: offset, length: length)
    }
}

private final class Task5NestedCaptureRaceFileSystem: AutomationRolloutFileSystem, @unchecked Sendable {
    private let local = LocalAutomationRolloutFileSystem()
    private let paths: RuntimePaths
    private(set) var discoveryCount = 0
    private(set) var lateCreated = false

    init(paths: RuntimePaths) { self.paths = paths }

    func discover(in directory: URL) throws -> [URL] {
        discoveryCount += 1
        return try local.discover(in: directory)
    }

    func directoryMetadata(for directory: URL) throws -> AutomationRolloutFileMetadata? {
        if !lateCreated, directory.lastPathComponent == "05" {
            try writeAutomationDeliverySessionFixture(
                paths: paths, automationId: "daily",
                sessionId: "019fd000-0000-7000-8000-000000000351",
                fileStamp: "2026-08-05T09-10-01",
                completedAt: "2026-08-05T13:10:01.000Z", message: "late nested"
            )
            lateCreated = true
        }
        return try local.directoryMetadata(for: directory)
    }

    func metadata(for file: URL) throws -> AutomationRolloutFileMetadata? {
        try local.metadata(for: file)
    }

    func read(file: URL, offset: UInt64, length: Int) throws -> Data {
        try local.read(file: file, offset: offset, length: length)
    }
}

private final class Task5QueuedMessageSource: MessageSource, @unchecked Sendable {
    private let messages: [MessageItem]
    init(messages: [MessageItem]) { self.messages = messages }
    func initializeCursor(state: inout BridgeState) async throws {}
    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        messages.filter { $0.rowId > afterRowId }
    }
}

private final class Task5CountingReplySink: ReplySink, @unchecked Sendable {
    private let lock = NSLock()
    private var sentTexts: [String] = []
    var sendCount: Int { lock.withLock { sentTexts.count } }
    var texts: [String] { lock.withLock { sentTexts } }
    func sendReply(recipient: String, service: String, text: String) async throws -> OutboundDeliveryEvidence {
        lock.withLock { sentTexts.append(text) }
        return OutboundDeliveryEvidence(transport: "test")
    }
    func sendAttachment(recipient: String, service: String, filePath: String) async throws -> OutboundDeliveryEvidence {
        lock.withLock { sentTexts.append("attachment:\(filePath)") }
        return OutboundDeliveryEvidence(transport: "test")
    }
}

private final class Task5TerminateOnSecondFetchSource: MessageSource, @unchecked Sendable {
    private let lock = NSLock()
    private let message: MessageItem
    private let termination: RuntimeTerminationController
    private var count = 0
    var fetchCount: Int { lock.withLock { count } }

    init(message: MessageItem, termination: RuntimeTerminationController) {
        self.message = message
        self.termination = termination
    }

    func initializeCursor(state: inout BridgeState) async throws {}

    func fetchNewMessages(afterRowId: Int64) async throws -> [MessageItem] {
        let ordinal = lock.withLock { () -> Int in
            count += 1
            return count
        }
        if ordinal >= 2 { termination.requestTermination() }
        return ordinal == 1 && message.rowId > afterRowId ? [message] : []
    }
}

private final class Task5CancellableProgressBackend: CodexBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var wasCancelled: Bool { lock.withLock { cancelled } }

    func invoke(
        _ request: PromptRequest,
        sessionId: String?,
        onEvent: (@Sendable (CodexStreamEvent) -> Void)?
    ) async throws -> CodexResponse {
        onEvent?(.progress("Background progress"))
        return try await withTaskCancellationHandler {
            while true { try await Task.sleep(nanoseconds: 1_000_000_000) }
        } onCancel: {
            self.lock.withLock { self.cancelled = true }
        }
    }
}

private final class Task5AdvancingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(start: Date) { value = start }
    lazy var now: @Sendable () -> Date = { [weak self] in
        guard let self else { return .distantPast }
        return self.lock.withLock {
            defer { self.value = self.value.addingTimeInterval(1) }
            return self.value
        }
    }
}

private final class Task5SwitchableStatePersistence: @unchecked Sendable {
    private let store: JSONFileStore<BridgeState>
    var failWrites = false
    init(store: JSONFileStore<BridgeState>) { self.store = store }
    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in
        guard let self else { return }
        if self.failWrites { throw Task5TestError.cursorSave }
        try self.store.save(state)
    }
}

private final class Task5RejectCompletedOutboundPersistence: @unchecked Sendable {
    private let store: JSONFileStore<BridgeState>
    init(store: JSONFileStore<BridgeState>) { self.store = store }
    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in
        guard let self else { return }
        if let status = state.lastOutboundSend?.status, status != "queued" {
            throw Task5TestError.cursorSave
        }
        try self.store.save(state)
    }
}

private final class Task5FailOnceCompletedOutboundPersistence: @unchecked Sendable {
    private let lock = NSLock()
    private let store: JSONFileStore<BridgeState>
    private var didFail = false
    private var completionFailures = 0
    var failedCompletionCount: Int { lock.withLock { completionFailures } }

    init(store: JSONFileStore<BridgeState>) { self.store = store }

    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in
        guard let self else { return }
        let shouldFail = self.lock.withLock { () -> Bool in
            guard !self.didFail,
                  let status = state.lastOutboundSend?.status,
                  status != "queued" else { return false }
            self.didFail = true
            self.completionFailures += 1
            return true
        }
        if shouldFail { throw Task5TestError.cursorSave }
        try self.store.save(state)
    }
}

private final class Task5CrashAfterDurableInboundState: @unchecked Sendable {
    private let store: JSONFileStore<BridgeState>
    private let rowId: Int64
    var armed = false
    private(set) var matchedSnapshots = 0

    init(store: JSONFileStore<BridgeState>, rowId: Int64) {
        self.store = store
        self.rowId = rowId
    }

    lazy var persist: @Sendable (BridgeState) throws -> Void = { [weak self] state in
        guard let self else { return }
        try self.store.save(state)
        if self.armed, state.lastProcessedRowId == self.rowId {
            self.matchedSnapshots += 1
            throw Task5TestError.cursorSave
        }
    }
}

private final class Task5CriticalFailureRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [CriticalStatePersistenceError] = []
    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return failures.count
    }
    lazy var record: @Sendable (CriticalStatePersistenceError) -> Void = { [weak self] error in
        guard let self else { return }
        self.lock.lock()
        self.failures.append(error)
        self.lock.unlock()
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
    private var mutationOnRead: (metadata: BridgeConfigurationFileMetadata, data: Data)?
    init(identity: String, modifiedAt: UInt64, changeAt: UInt64 = 0, size: UInt64, data: Data) {
        metadataValue = .init(identity: identity, modificationStamp: modifiedAt, changeStamp: changeAt, size: size)
        self.data = data
    }
    func metadata() throws -> BridgeConfigurationFileMetadata? { metadataValue }
    func read() throws -> Data {
        contentReadCount += 1
        if let mutationOnRead {
            self.mutationOnRead = nil
            metadataValue = mutationOnRead.metadata
            data = mutationOnRead.data
        }
        return data
    }
    func replace(identity: String, modifiedAt: UInt64, changeAt: UInt64 = 0, data: Data) {
        self.data = data
        metadataValue = .init(identity: identity, modificationStamp: modifiedAt, changeStamp: changeAt, size: UInt64(data.count))
    }
    func resetReadCount() { contentReadCount = 0 }
    func mutateOnNextRead(identity: String, modifiedAt: UInt64, data: Data) {
        mutationOnRead = (
            .init(identity: identity, modificationStamp: modifiedAt, changeStamp: modifiedAt, size: UInt64(data.count)),
            data
        )
    }
}
